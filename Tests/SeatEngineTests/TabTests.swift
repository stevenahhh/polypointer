import SeatCore
import SeatEngine
import Synchronization
import Testing

/// The two windows of the agent are tabs of one window.
private final class FakeTabs: TabSource {
    private let selected = Mutex(Fixture.agentWindow)
    private let onQuestion: @Sendable () -> Void

    init(onQuestion: @escaping @Sendable () -> Void = {}) { self.onQuestion = onQuestion }

    func select(_ window: WindowRef) { selected.withLock { $0 = window } }
    func isUnselectedTab(_ window: WindowRef) async -> Bool {
        onQuestion()
        return window != selected.withLock { $0 }
    }
    func otherTabs(of window: WindowRef) async -> Set<WindowRef> {
        Set([Fixture.agentWindow, Fixture.otherAgentWindow]).subtracting([window])
    }
}

/// The button under the target. Only "Save" is safe.
private final class ChangingButton: RiskClassifier {
    private let label = Mutex("Save")

    func rename(_ name: String) { label.withLock { $0 = name } }
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        let label = label.withLock { $0 }
        return RiskAssessment(level: label == "Save" ? .safe : .risky, label: label, identity: label, surroundings: .none)
    }
}

struct TabTests {
    @Test func aTargetThatChangesDuringTheQuestionAboutTheTabIsRatedAsItIsThen() async throws {
        let button = ChangingButton(), backend = FakeBackend(.accessibility)
        let h = try Harness([backend], classifier: button, tabs: FakeTabs { button.rename("Delete") })
        #expect(try await h.perform(Fixture.click, try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(backend.performCount == 0)
    }

    @Test func nothingIsPerformedInATabThatIsNotSelectedAndTheLeaseStays() async throws {
        let tabs = FakeTabs(), backend = FakeBackend(.accessibility)
        let h = try Harness([backend], tabs: tabs)
        let seat = try await h.seat()
        tabs.select(Fixture.otherAgentWindow)
        #expect(try await h.perform(Fixture.click, seat).outcome == .refused(.tabNotSelected))
        #expect(try await h.leased(seat) == Fixture.agentWindow)
        tabs.select(Fixture.agentWindow)
        #expect(try await h.perform(Fixture.click, seat).outcome == Fixture.verifiedClick)
    }

    @Test func twoSeatsCannotHoldTwoTabsOfOneWindow() async throws {
        let h = try Harness([])
        let first = try await h.seat(), second = try await h.open()
        let tab = LeaseCandidate(
            window: Fixture.otherAgentWindow, bundleIdentifier: "com.example.editor", otherTabs: [Fixture.agentWindow])
        await #expect(throws: LeaseError.otherTabHeld) { try await within { try await h.engine.lease(tab, for: second) } }
        try await within { try await h.engine.lease(tab, for: first) }
        #expect(try await h.leased(first) == Fixture.otherAgentWindow)
    }

    /// Nothing was sent, so the refusal names the tab and not what the driver ran into.
    @Test func aTabThatIsLeftBeforeTheInputIsRefusedAsATab() async throws {
        let tabs = FakeTabs()
        let backend = FakeBackend(.accessibility, script: { _, _ throws(ActionError) in
            tabs.select(Fixture.otherAgentWindow)
            throw .notDispatched(.staleElement)
        })
        let h = try Harness([backend], tabs: tabs)
        #expect(try await h.perform(Fixture.click, try await h.seat()).outcome == .refused(.tabNotSelected))
    }
}
