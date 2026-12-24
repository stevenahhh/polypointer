import AppKit
import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import MCPHost
@testable import OverlayUI
@testable import PolypointerApp

/// Ends an app as AppKit documents it: for `.terminateLater` it runs the run loop until the reply.
@MainActor
final class FakeAppKit {
    enum End { case ended, hung }

    weak var delegate: AppDelegate?
    private(set) var end: End?
    private var isReplied = false

    var asEnd: AppKitEnd {
        AppKitEnd(terminate: { [self] in terminate() }, reply: { [self] _ in isReplied = true })
    }

    /// A logout calls this without asking the app first.
    func terminate() {
        guard let delegate, delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater else {
            end = .ended
            return
        }
        let limit = Date(timeIntervalSinceNow: 10)
        while !isReplied, Date() < limit { CFRunLoopRunInMode(.defaultMode, 0.05, false) }
        end = isReplied ? .ended : .hung
    }
}

/// Posts one event and holds its input until the engine gives up on it.
final class HoldingBackend: InputBackend {
    let kind = BackendKind.accessibility
    private let state = Mutex<(posted: Int, released: Int)>((0, 0))
    private let onRelease: @Sendable () async -> Void

    init(onRelease: @escaping @Sendable () async -> Void = {}) { self.onRelease = onRelease }

    var posted: Int { state.withLock { $0.posted } }
    var released: Int { state.withLock { $0.released } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize(texts: .compared)
        state.withLock { $0.posted += 1 }
        while !Task.isCancelled { await Task.yield() }
        throw .stopped
    }

    func releaseAll(seat: SeatID) async {
        await onRelease()
        state.withLock { $0.released += 1 }
    }
}

/// Its `offer` blocks the engine, which no backend may do.
final class StuckBackend: InputBackend {
    let kind = BackendKind.accessibility
    let free = DispatchSemaphore(value: 0), isAsked = Shared(false)
    private let onRelease: @Sendable () -> Void

    init(onRelease: @escaping @Sendable () -> Void) { self.onRelease = onRelease }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        isAsked.set(true)
        free.wait()
        free.signal()
        return nil
    }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        throw .notDispatched(.unsupported)
    }

    func releaseAll(seat: SeatID) async { onRelease() }
}

extension WholeProcessTests {
    /// From the quit to the end of the process. One at a time, because a signal reaches every app here.
    @MainActor
    @Suite struct QuitTests {
        enum Way: CaseIterable { case menu, logout, terminated, interrupted, hungUp }

        private static func quit(_ app: TestApp, _ way: Way) throws {
            switch way {
            case .menu:
                let item = try #require(app.composition.menu.items().first { $0.title == "Quit Polypointer" })
                _ = item.target?.perform(item.action, with: item)
            case .logout:
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated { app.appKit.terminate() }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            case .terminated: kill(getpid(), SIGTERM)
            case .interrupted: kill(getpid(), SIGINT)
            case .hungUp: kill(getpid(), SIGHUP)
            }
        }

        /// While an action holds input: it is released, the agent is told, and only then the overlay goes.
        @Test(arguments: Way.allCases) func everyWayToQuitStopsTheAgentsAndEndsTheApp(_ way: Way) async throws {
            struct Look { var ask: (@Sendable () async -> Bool)? }
            let look = Mutex(Look()), wasStopped = Shared<[Bool]>([])
            let backend = HoldingBackend(onRelease: {
                if let isStopped = await look.withLock({ $0 }).ask?() { wasStopped.set(wasStopped.value + [isStopped]) }
            })
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]), delegated: true)
            try await app.start()
            look.withLock { $0.ask = { [host = app.host] in await host.snapshot().isStopped } }
            let agent = try await app.agent(leasing: Desk.first)
            try await eventually("the focus is known") { await app.isFocusKnown() }
            async let receipt = agent.click()
            try await eventually("input is held") { backend.posted == 1 }

            try Self.quit(app, way)
            try await eventually("AppKit got its answer") { app.appKit.end != nil }
            #expect(app.appKit.end == .ended)
            #expect(try await receipt.outcome == "stopped")
            #expect(backend.released > 0)
            #expect(!wasStopped.value.isEmpty && !wasStopped.value.contains(false))
            #expect(await app.leases().isEmpty)
            #expect(!app.registrar.isRegistered)
            #expect(!app.processEnded.value)
            app.delegate?.cancelSignals()
        }

        /// Holds the main thread. True when the engine stopped meanwhile.
        private static func stopsWhileTheMainThreadIsHeld(_ host: SeatHost, by action: () -> Void) -> Bool {
            let stopped = DispatchSemaphore(value: 0)
            action()
            Task.detached {
                while await !host.snapshot().isStopped { await Task.yield() }
                stopped.signal()
            }
            return stopped.wait(timeout: .now() + 10) == .success
        }

        @Test func aSignalToQuitStopsTheEngineWithoutTheMainThread() async throws {
            let app = try TestApp(delegated: true)
            try await app.start()
            #expect(Self.stopsWhileTheMainThreadIsHeld(app.host) { kill(getpid(), SIGTERM) })
            try await eventually("AppKit got its answer") { app.appKit.end != nil }
            #expect(app.appKit.end == .ended)
            app.delegate?.cancelSignals()
        }

        /// As when the main thread never gets to the shutdown, so nobody closes the seats.
        @Test func aShutdownThatHangsReleasesWhatIsHeldAndEndsTheProcess() async throws {
            let ended = Shared(false), endedBeforeRelease = Shared<[Bool]>([])
            let backend = HoldingBackend(onRelease: { endedBeforeRelease.set(endedBeforeRelease.value + [ended.value]) })
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]), onProcessEnd: { ended.set(true) })
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            app.composition.control.beginEnd()
            try await eventually("the engine stopped") { await app.host.snapshot().isStopped }
            #expect(!ended.value)
            app.waits.expire(EngineControl.endLimit)
            try await eventually("the process ended") { ended.value }
            #expect(!endedBeforeRelease.value.isEmpty && !endedBeforeRelease.value.contains(true))
            #expect(await app.leases().isEmpty)
            withExtendedLifetime(agent) {}
            await app.stop()
        }

        /// No stop and no closing of a seat gets through then, so the backends are asked directly.
        @Test func aStuckEngineDoesNotKeepTheProcessOrItsInput() async throws {
            let ended = Shared(false), endedBeforeRelease = Shared<[Bool]>([])
            let backend = StuckBackend(onRelease: { endedBeforeRelease.set(endedBeforeRelease.value + [ended.value]) })
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]), onProcessEnd: { ended.set(true) })
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            try await eventually("the focus is known") { await app.isFocusKnown() }
            async let receipt = agent.click()
            try await eventually("the engine is stuck") { backend.isAsked.value }
            app.composition.control.beginEnd()
            app.waits.expire(EngineControl.endLimit)
            app.waits.expire(EngineControl.releaseLimit)
            try await eventually("the process ended") { ended.value }
            #expect(endedBeforeRelease.value == [false])
            backend.free.signal()
            _ = try await receipt
            await app.stop()
        }

        /// The release may hang as well.
        @Test func aStuckReleaseDoesNotKeepTheProcess() async throws {
            let free = Shared(false), ended = Shared(false)
            let backend = FakeBackend(onRelease: { while !free.value { await Task.yield() } })
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]), onProcessEnd: { ended.set(true) })
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            app.composition.control.beginEnd()
            for limit in [EngineControl.endLimit, EngineControl.releaseLimit, EngineControl.releaseLimit] { app.waits.expire(limit) }
            try await eventually("the process ended") { ended.value }
            free.set(true)
            withExtendedLifetime(agent) {}
            await app.stop()
        }

        /// It would act on a page that goes away, and the page would see the button go down but not up.
        @Test func theBrowserQuitsAfterItsInputWasReleased() async throws {
            let backend = HoldingBackend(), releasedAtClose = Shared<[Int]>([])
            let browser = AgentBrowser(open: {}, close: { releasedAtClose.set(releasedAtClose.value + [backend.released]) })
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()], browser: browser))
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            try await eventually("the focus is known") { await app.isFocusKnown() }
            async let receipt = agent.click()
            try await eventually("input is held") { backend.posted == 1 }
            await app.stop()
            #expect(try await receipt.outcome == "stopped")
            #expect(releasedAtClose.value.count == 1 && releasedAtClose.value.allSatisfy { $0 > 0 })
            #expect(await app.leases().isEmpty)
        }

        @Test func nothingResumesOrOpensAnAppThatEnds() async throws {
            let app = try TestApp()
            app.composition.control.beginEnd()
            await app.composition.start()
            #expect(!FileManager.default.fileExists(atPath: app.socket))
            try await eventually("the engine stopped") { await app.host.snapshot().isStopped }
            await app.composition.control.resume(since: app.host.snapshot().stopEpoch)
            #expect(await app.host.snapshot().isStopped)
            await app.stop()
        }

        /// Its stop would reach nobody, and its end must not reach the first app.
        @Test func aSecondAppQuitsAndLeavesTheFirstAlone() async throws {
            let backend = FakeBackend()
            let first = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
            try await first.start()
            let agent = try await first.agent(leasing: Desk.first)
            let second = try TestApp(delegated: true, beside: first)
            try await eventually("AppKit got its answer") { second.appKit.end != nil }
            #expect(second.appKit.end == .ended)
            #expect(await !first.host.snapshot().isStopped)
            try await eventually("the first app goes on") { try await agent.click().outcome == "done" }
            second.delegate?.cancelSignals()
            await first.stop()
        }

        /// Belongs to this suite because its signal reaches every app here.
        @Test func theTestHookStopsThroughTheOverlayAndNothingActsAfterwards() async throws {
            let backend = FakeBackend()
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader()]), delegated: true)
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            async let receipt = agent.click()
            try await eventually("the person is asked") { app.surface.current != nil }
            kill(getpid(), SIGUSR1)
            let stopped = try await receipt
            #expect(stopped.outcome == "stopped")
            #expect(stopped.reason == "stopped_by_person")
            #expect(app.surface.current == nil)
            #expect(try await agent.click().outcome == "stopped")
            #expect(backend.performed.isEmpty)
            app.delegate?.cancelSignals()
            await app.stop()
        }

        /// The engine alone would end the action and leave the question about another program on the screen.
        @Test func aStopEndsEveryPromptAtOnce() async throws {
            let app = try TestApp()
            try await app.start()
            let agent = try Agent(path: app.socket)
            async let refusal = agent.initialize()
            try await eventually("the person is asked") { app.surface.current != nil }
            app.composition.stopAll()
            #expect(app.surface.current == nil)
            #expect(try await refusal != nil)
            await app.stop()
        }
    }
}
