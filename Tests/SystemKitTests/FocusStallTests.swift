import SeatCore
import Synchronization
import Testing
@testable import SystemKit

/// The focus must not stay unknown when it can be read. One change that settles it is placed at
/// every step of a search that would otherwise give up: after each call to the app, after each
/// listing, and before, at and after each timer.
struct FocusStallTests {
    enum Change: CaseIterable {
        /// A moves away from its look-alike, reported as a layout change.
        case move
        /// The look-alike closes.
        case close
        /// The human goes to a third window.
        case focus
    }

    /// Counts the steps of a search and makes the change at one of them.
    private final class Script: Sendable {
        private let step = Atomic<Int>(0)
        private let at: Int
        private let change: @Sendable () -> Void

        init(at: Int, _ change: @escaping @Sendable () -> Void) {
            self.at = at
            self.change = change
        }

        var steps: Int { step.load(ordering: .sequentiallyConsistent) }

        func next() {
            if step.add(1, ordering: .sequentiallyConsistent).newValue == at { change() }
        }
    }

    /// Retry timers fire at once; the limits of calls and turns never pass.
    private struct RetryClock: EngineClock {
        let script: OneShotScript
        var now: Moment { Moment(sinceOrigin: .zero) }

        func sleep(until deadline: Moment) async throws {
            guard HumanFocusMonitor.retryDelays.contains(deadline.sinceOrigin) else {
                try await Task.sleep(for: .seconds(3600))
                return
            }
            script.next()
            try Task.checkCancellation()
            script.next()
        }
    }

    /// The clock exists before the services that the change needs.
    private final class OneShotScript: Sendable {
        private let script = Mutex<Script?>(nil)
        func set(_ value: Script) { script.withLock { $0 = value } }
        func next() { script.withLock { $0 }?.next() }
    }

    private static let c = WindowRef(pid: Fixture.editor, windowID: 4)
    private static let shownC = Fixture.shown(4, Fixture.framePage, nil)

    /// Returns the last focus and the number of steps that the search took.
    private func search(_ change: Change, at step: Int) async throws -> (focus: HumanFocus, steps: Int) {
        let slot = OneShotScript()
        let server = FakeWindowServer([]), accessibility = FakeAccessibility()
        let services = SystemServices(clock: RetryClock(script: slot), server: server, accessibility: accessibility)
        let a = Fixture.shown(1, Fixture.frameA, nil), b = Fixture.shown(2, Fixture.frameA, nil)
        let infoB = Fixture.info(Fixture.b, Fixture.frameA, nil), infoC = Fixture.info(Self.c, Fixture.framePage, nil)
        server.set([Fixture.info(Fixture.a, Fixture.frameA, nil), infoB, infoC])
        accessibility.setWindows([a, b, Self.shownC], pid: Fixture.editor)
        accessibility.setFocused(a, pid: Fixture.editor)

        let script = Script(at: step) {
            switch change {
            case .move:
                let moved = Fixture.shown(1, Fixture.frameB, nil)
                server.set([Fixture.info(Fixture.a, Fixture.frameB, nil), infoB, infoC])
                accessibility.setWindows([moved, b, Self.shownC], pid: Fixture.editor)
                accessibility.setFocused(moved, pid: Fixture.editor)
                accessibility.notifyLayout(Fixture.editor)
            case .close:
                server.set([Fixture.info(Fixture.a, Fixture.frameA, nil), infoC])
                accessibility.setWindows([a, Self.shownC], pid: Fixture.editor)
                accessibility.notifyClose(b)
            case .focus:
                accessibility.setFocused(Self.shownC, pid: Fixture.editor)
                accessibility.notifyFocus(Fixture.editor)
            }
        }
        slot.set(script)
        accessibility.afterEachCall { script.next() }
        server.afterEachListing { script.next() }
        services.focus.appActivated(Fixture.editor)
        try await within { await services.focus.settled() }
        return (services.focus.trail(since: nil).current, script.steps)
    }

    @Test(arguments: Change.allCases)
    func changeAtAnyStepOfASearchIsNotMissed(_ change: Change) async throws {
        let unsettled = try await search(change, at: 0)
        #expect(unsettled.focus == .unknown(frontApp: Fixture.editor))
        // Two reads of two calls, a listing and three subscriptions per attempt; two steps per timer.
        let retries = HumanFocusMonitor.retryDelays.count
        try #require(unsettled.steps == (retries + 1) * 8 + retries * 2)
        for step in 1...unsettled.steps {
            let end = try await search(change, at: step).focus
            #expect(end == .window(change == .focus ? Self.c : Fixture.a), "\(change) at step \(step)")
        }
    }
}
