import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// Posts one event for each step of the test, like a drag, until its permit refuses one. It keeps no thread
/// busy in between.
private final class DraggingBackend: InputBackend {
    let kind = BackendKind.accessibility
    private let state = Mutex<(events: [WindowRef: Int], refusal: ActionError?)>(([:], nil))
    private let (steps, next) = AsyncStream.makeStream(of: Void.self)

    func step() { next.yield() }
    func events(in window: WindowRef) -> Int { state.withLock { $0.events[window] ?? 0 } }
    var refusal: ActionError? { state.withLock { $0.refusal } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let window = permit.window
        for await _ in steps {
            do throws(ActionError) { try permit.authorize(texts: .compared) } catch {
                state.withLock { $0.refusal = error }
                throw error
            }
            state.withLock { $0.events[window, default: 0] += 1 }
        }
        throw .stopped
    }

    func releaseAll(seat: SeatID) async {}
}

/// Each of these does something to the whole test process: it blocks threads for tasks, or sends a signal that every
/// app with a delegate hears. So they run one after another.
@Suite(.serialized) struct WholeProcessTests {}

extension WholeProcessTests {
    /// The person stops everything while the engine answers nobody.
    @MainActor
    @Suite struct StuckEngineTests {
        enum End: CaseIterable { case stop, quit, sleep, lock }

        /// Returns the reason an agent must hear.
        private static func end(_ app: TestApp, _ end: End) -> String {
            switch end {
            case .stop: app.composition.stopAll()
            case .quit: app.composition.control.beginEnd()
            case .sleep:
                // The engine cannot say that everything was released, so the wait for it runs out.
                app.waits.expire(EngineControl.releaseLimit)
                app.report(.macSlept)
                return "mac_went_to_sleep"
            case .lock:
                app.report(.screenLocked)
                return "screen_locked"
            }
            return "stopped_by_person"
        }

        /// The call that finds the engine stuck comes from another agent, or from the one that acts.
        @Test(arguments: End.allCases, [true, false])
        func theNextEventOfARunningActionIsRefused(_ end: End, _ hasOtherAgent: Bool) async throws {
            let backend = DraggingBackend(), look = StuckLook()
            let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
            try await app.start()
            let agent = try await app.agent(leasing: Desk.first)
            var other: Agent?
            if hasOtherAgent {
                // The person allowed the program already, so nobody is asked.
                let second = try Agent(path: app.socket)
                try #require(try await second.initialize() == nil)
                _ = try await second.call("window_lease", ["window_id": Int(Desk.second.windowID)])
                other = second
            }
            let engine = app.host.engine, seat = try #require(await app.host.snapshot().seats.first).id
            try await eventually("the focus is known") { await app.isFocusKnown() }
            async let drag = agent.click()
            for _ in 0..<3 { backend.step() }
            try await eventually("events are posted") { backend.events(in: Desk.first) == 3 }
            app.stuckLook.set(look)
            let late = Task { [other] in
                if let other { return try await other.click().outcome == "stopped" }
                let receipt = await engine.perform(.click(.element(ElementRef(token: "e1"))), seat: seat, in: Desk.first)
                guard case .stopped(_, eventsPosted: 0) = receipt.outcome else { return false }
                return true
            }
            try await eventually("the engine is stuck") { look.isAsked.value }

            let reason = Self.end(app, end)
            // The engine is still stuck here. The end of the app has no picture of its own.
            if end != .quit { #expect(app.overlay.menu.menu.items[0].title.hasPrefix("Stopped")) }
            backend.step()
            try await eventually("the next event was refused") { backend.refusal != nil }
            #expect(backend.refusal == .stopped)
            app.stuckLook.set(nil)
            look.free()
            let stopped = try await drag
            #expect(stopped.outcome == "stopped" && stopped.reason == reason)
            #expect(try await late.value)
            #expect(backend.events(in: Desk.first) == 3 && backend.events(in: Desk.second) == 0)
            await app.stop()
        }
    }
}
