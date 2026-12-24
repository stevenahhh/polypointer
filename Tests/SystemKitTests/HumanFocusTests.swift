@_spi(PermitMint) import SeatCore
import Testing
@testable import SystemKit

struct HumanFocusTests {
    let harness = Harness()
    var focus: HumanFocusMonitor { harness.focus }

    private struct AllowAll: GuardPolicy {
        func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? { .verifyOnly }
    }

    private func allows(_ window: WindowRef) -> Bool {
        let context = OfferContext(seat: SeatID(slot: 0, serial: 1), window: window, proximity: proximity(window))
        return UnknownFocusPolicy(base: AllowAll(), monitor: focus).plan(for: Offer(), context: context) != nil
    }

    private func proximity(_ window: WindowRef) -> Proximity {
        Proximity(target: window, humanKeyWindow: focus.humanKeyWindow)
    }

    @Test func nothingIsAllowedBeforeTheFirstNotification() {
        #expect(focus.focus == .unknown)
        #expect(!allows(Fixture.a) && !allows(Fixture.page))
    }

    @Test func activationReportsTheKeyWindowOfTheNewApp() async throws {
        try await harness.activate(Fixture.editor)
        #expect(focus.humanKeyWindow == Fixture.a)
        #expect(!allows(Fixture.a) && allows(Fixture.b) && allows(Fixture.page))
        try await harness.activate(Fixture.browser)
        #expect(focus.humanKeyWindow == Fixture.page)
    }

    @Test func oldWindowIsNotReportedOnceAChangeWasNotified() async throws {
        try await harness.activate(Fixture.editor)
        let before = proximity(Fixture.b)
        harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
        let blocker = harness.accessibility.hang(Fixture.editor)
        harness.accessibility.notifyFocus(Fixture.editor)

        #expect(focus.focus == .app(Fixture.editor))
        #expect(!allows(Fixture.a) && !allows(Fixture.b) && allows(Fixture.page))
        #expect(proximity(Fixture.b) != before, "a gesture in B must be judged again")

        blocker.open()
        try await harness.settle()
        #expect(focus.focus == .window(Fixture.b))
    }

    @Test func switchToAnotherAppChangesTheProximityOfItsWindows() async throws {
        try await harness.activate(Fixture.editor)
        let before = proximity(Fixture.page)
        let blocker = harness.accessibility.hang(Fixture.browser)
        focus.appActivated(Fixture.browser)
        #expect(!allows(Fixture.page) && allows(Fixture.b))
        #expect(proximity(Fixture.page) != before, "a gesture in the page must be judged again")
        blocker.open()
        try await harness.settle()
        #expect(focus.focus == .window(Fixture.page))
    }

    @Test func changeDuringTheReadDropsTheOldAnswer() async throws {
        harness.accessibility.duringNextFocusRead { [accessibility = harness.accessibility] in
            accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
            accessibility.notifyFocus(Fixture.editor)
        }
        try await harness.activate(Fixture.editor)
        #expect(focus.focus == .window(Fixture.b))
    }

    @Test func answerOfTheAppThatLostTheFrontIsDropped() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        focus.appActivated(Fixture.editor)
        try await blocker.entered()
        try await harness.activate(Fixture.browser)
        blocker.open()
        // The editor's lane is free again only after its late answer was handled.
        try await within { [harness] in
            try await harness.lanes.withTurn(for: Fixture.editor, until: harness.clock.now + .seconds(1)) { _ in }
        }
        #expect(focus.focus == .window(Fixture.page))
        harness.accessibility.notifyFocus(Fixture.editor)
        #expect(focus.focus == .window(Fixture.page))
    }

    @Test func hungAppStaysUnknownAndIsReadWhenItRecovers() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        focus.appActivated(Fixture.editor)
        try await blocker.entered()
        try await harness.clock.waitForSleeper(in: .seconds(1))
        harness.clock.advance(by: .seconds(1))
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(focus.focus == .app(Fixture.editor))
        harness.clock.advance(by: .milliseconds(100))
        try await harness.clock.waitForSleeper(in: .seconds(60))
        #expect(!allows(Fixture.b))
        blocker.open()
        try await harness.settle()
        #expect(focus.focus == .window(Fixture.a))
    }

    @Test func appThatNeverAnswersIsLeftUnknownWithNoTimerRunning() async throws {
        harness.accessibility.setFocused(nil, pid: Fixture.editor)
        focus.appActivated(Fixture.editor)
        for delay in HumanFocusMonitor.retryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        try await harness.settle()
        #expect(harness.accessibility.focusReads == HumanFocusMonitor.retryDelays.count + 1)
        #expect(focus.focus == .app(Fixture.editor))
        #expect(harness.clock.sleeperCount == 0)
    }

    @Test func windowsThatLookAlikeLeaveTheFocusUnknown() async throws {
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, "A")])
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(harness.accessibility.focusReads == 1)
        #expect(focus.focus == .app(Fixture.editor))
        harness.server.set([Fixture.infoA, Fixture.infoB])
        harness.accessibility.notifyFocus(Fixture.editor)
        try await harness.settle()
        #expect(focus.focus == .window(Fixture.a))
    }

    @Test func exitOfTheFrontAppLeavesNothingAllowed() async throws {
        try await harness.activate(Fixture.editor)
        harness.services.processExited(Fixture.browser)
        #expect(focus.focus == .window(Fixture.a))
        harness.services.processExited(Fixture.editor)
        #expect(!allows(Fixture.b) && !allows(Fixture.page))
    }

    @Test func borrowKeepsReportingTheWindowOfTheHuman() async throws {
        try await harness.activate(Fixture.editor)
        #expect(focus.beginBorrow() == Fixture.a)
        #expect(focus.beginBorrow() == nil)
        harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
        harness.accessibility.notifyFocus(Fixture.editor)
        #expect(focus.humanKeyWindow == Fixture.a)
        try await harness.settle()
        #expect(focus.humanKeyWindow == Fixture.a)

        harness.accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
        focus.endBorrow()
        #expect(focus.focus != .window(Fixture.b))
        try await harness.settle()
        #expect(focus.focus == .window(Fixture.a))
    }

    @Test func borrowDoesNotHideASwitchToAnotherApp() async throws {
        #expect(focus.beginBorrow() == nil, "an unknown window cannot be restored")
        try await harness.activate(Fixture.editor)
        #expect(focus.beginBorrow() == Fixture.a)
        try await harness.activate(Fixture.browser)
        #expect(focus.focus == .window(Fixture.page))
    }
}
