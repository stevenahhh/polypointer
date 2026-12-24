import AppKit
import Dispatch
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import Synchronization
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// Holds input until its permit is void, and says on which thread it heard of that.
private final class ToldBackend: InputBackend {
    let kind = BackendKind.accessibility
    let holds = Shared(false), toldOnMainThread = Shared<Bool?>(nil), told = DispatchSemaphore(value: 0)

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let watch = permit.stopCheck.whenStopped { [toldOnMainThread, told] in
            toldOnMainThread.set(Thread.isMainThread)
            told.signal()
        }
        defer { watch.end() }
        try permit.authorize(texts: .compared)
        holds.set(true)
        while toldOnMainThread.value == nil { await Task.yield() }
        try permit.authorize(texts: .compared)
        throw .stopped
    }

    func releaseAll(seat: SeatID) async {}
}

/// Every thread for tasks is blocked, and more tasks wait than there can be threads. A task that starts
/// after these gets no turn before `free`.
private final class FullPool: Sendable {
    private static let tasks = 256
    private let gate = DispatchSemaphore(value: 0)
    let hadRoom = Shared(false)

    init() {
        for _ in 0..<Self.tasks { Task.detached(priority: .userInitiated) { [gate] in Self.block(gate) } }
        Task.detached(priority: .userInitiated) { [hadRoom] in hadRoom.set(true) }
    }

    private static func block(_ gate: DispatchSemaphore) { gate.wait() }

    func free() { for _ in 0..<Self.tasks { gate.signal() } }
}

extension WholeProcessTests {
    /// The person stops everything while the engine answers nobody and no task gets a thread.
    @MainActor
    @Suite struct FullPoolTests {
        enum Way: CaseIterable {
            case menu, shortcut, testHook, sleep, lock, lockUnknown, otherUser, quitFromMenu, logout, hang

            var cause: StopCause {
                switch self {
                case .sleep: .macSlept
                case .lock: .screenLocked
                case .lockUnknown: .screenLockUnknown
                case .otherUser: .otherUser
                case .hang: .notResponding
                case .menu, .shortcut, .testHook, .quitFromMenu, .logout: .humanStop
                }
            }

            var isQuit: Bool { self == .quitFromMenu || self == .logout }
        }

        private static func press(_ title: String, in items: [NSMenuItem]) throws {
            let item = try #require(items.first { $0.title.hasPrefix(title) })
            _ = item.target?.perform(item.action, with: item)
        }

        private static func stop(_ app: TestApp, _ way: Way, _ backend: ToldBackend) throws {
            switch way {
            case .menu: try press("Stop All Agents", in: app.overlay.menuItems)
            case .shortcut: app.registrar.press()
            case .testHook: app.composition.stopAll()
            case .sleep, .lock, .lockUnknown, .otherUser: app.report(way.cause)
            case .quitFromMenu: try press("Quit Polypointer", in: app.composition.menu.items())
            case .logout: _ = app.delegate?.applicationShouldTerminate(NSApplication.shared)
            case .hang:
                app.waits.expire(MainThreadWatch.rest)
                for _ in 0..<MainThreadWatch.patience { app.waits.expire(MainThreadWatch.pause) }
                // It holds the main thread, so the watch gets no answer. The limit only turns a hang of the test into a failure.
                try #require(backend.told.wait(timeout: .now() + 10) == .success)
            }
        }

        @Test(arguments: Way.allCases) func aStopIsInForceBeforeItsCallReturns(_ way: Way) async throws {
            let backend = ToldBackend(), look = StuckLook()
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]), delegated: true)
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first), other = try Agent(path: app.socket)
            try #require(try await other.initialize() == nil)
            _ = try await other.call("window_lease", ["window_id": Int(Desk.second.windowID)])
            try await eventually("the focus is known") { await app.isFocusKnown() }
            async let held = agent.click()
            try await eventually("input is held") { backend.holds.value }
            let epoch = await app.host.snapshot().stopEpoch, control = app.composition.control
            app.stuckLook.set(look)
            async let late = other.click()
            try await eventually("the engine is stuck") { look.isAsked.value }
            // Before sleep the app waits for the engine, which does not answer here.
            if way == .sleep { app.waits.expire(EngineControl.releaseLimit) }
            #expect(control.unseenStop(since: epoch) == nil)

            // From here to `free` nothing waits, so other tests are held up only for a moment.
            let pool = FullPool()
            let failure = Result { try Self.stop(app, way, backend) }
            let toldOnMainThread = backend.toldOnMainThread.value, unseen = control.unseenStop(since: epoch), hadRoom = pool.hadRoom.value
            pool.free()
            try failure.get()
            #expect(toldOnMainThread == (way != .hang))
            #expect(unseen == way.cause)
            #expect(!hadRoom)

            app.stuckLook.set(nil)
            look.free()
            #expect(try await held.outcome == "stopped")
            #expect(try await late.outcome == "stopped")
            let now = await app.host.snapshot()
            #expect(now.isStopped && now.stopCause == way.cause)
            if way == .quitFromMenu { try await eventually("AppKit got its answer") { app.appKit.end != nil } }
            if way.isQuit { await app.composition.shutDown() } else { await app.stop() }
            app.delegate?.cancelSignals()
        }
    }
}
