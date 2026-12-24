import SeatCore
import Testing
@testable import SystemKit

struct HumanFocusTests {
    let harness = Harness()
    var focus: HumanFocusMonitor { harness.focus }

    private var current: HumanFocus { focus.trail(since: nil).current }

    /// The engine refuses a window whose proximity is unknown or `sameWindow`.
    private func allows(_ window: WindowRef) -> Bool {
        ![nil, .sameWindow].contains(Proximity(target: window, humanFocus: current))
    }

    @Test func nothingIsAllowedBeforeTheFirstNotification() {
        #expect(current == .unknown(frontApp: nil))
        #expect(!allows(Fixture.a) && !allows(Fixture.page))
    }

    @Test func activationReportsTheKeyWindowOfTheNewApp() async throws {
        try await harness.activate(Fixture.editor)
        #expect(current == .window(Fixture.a))
        #expect(!allows(Fixture.a) && allows(Fixture.b) && allows(Fixture.page))
        try await harness.activate(Fixture.browser)
        #expect(current == .window(Fixture.page))
    }

    @Test func oldWindowIsNotReportedOnceAChangeWasNotified() async throws {
        try await harness.activate(Fixture.editor)
        harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
        let blocker = harness.accessibility.hang(Fixture.editor)
        harness.accessibility.notifyFocus(Fixture.editor)

        #expect(current == .unknown(frontApp: Fixture.editor))
        #expect(!allows(Fixture.a) && !allows(Fixture.b) && allows(Fixture.page))

        blocker.open()
        try await harness.settle()
        #expect(current == .window(Fixture.b))
    }

    @Test func switchToAnotherAppLeavesOnlyItsWindowsUnknown() async throws {
        try await harness.activate(Fixture.editor)
        let blocker = harness.accessibility.hang(Fixture.browser)
        focus.appActivated(Fixture.browser)
        #expect(!allows(Fixture.page) && allows(Fixture.b))
        blocker.open()
        try await harness.settle()
        #expect(current == .window(Fixture.page))
    }

    @Test func changeDuringTheReadDropsTheOldAnswer() async throws {
        harness.accessibility.duringNextFocusRead { [accessibility = harness.accessibility] in
            accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
            accessibility.notifyFocus(Fixture.editor)
        }
        try await harness.activate(Fixture.editor)
        #expect(current == .window(Fixture.b))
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
        #expect(current == .window(Fixture.page))
        harness.accessibility.notifyFocus(Fixture.editor)
        #expect(current == .window(Fixture.page))
    }

    @Test func hungAppStaysUnknownAndIsReadWhenItRecovers() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        focus.appActivated(Fixture.editor)
        try await blocker.entered()
        try await harness.clock.waitForSleeper(in: .seconds(1))
        harness.clock.advance(by: .seconds(1))
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
        harness.clock.advance(by: .milliseconds(100))
        try await harness.clock.waitForSleeper(in: .seconds(60))
        #expect(!allows(Fixture.b))
        blocker.open()
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    @Test func appThatGetsAKeyWindowDuringTheListingIsNotWithoutOne() async throws {
        harness.accessibility.setNoFocusedWindow(pid: Fixture.editor)
        harness.server.set([Fixture.infoPage])
        harness.server.afterListing(1) { [accessibility = harness.accessibility] in
            accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
        }
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
    }

    @Test func frontAppWithoutAProcessIdentifierIsNotKnown() {
        focus.appActivated(-1)
        #expect(current == .unknown(frontApp: nil))
    }

    @Test func visitStaysInTheTrailAfterTheHumanLeft() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        for window in [Fixture.shownB, Fixture.shownA] {
            harness.accessibility.setFocused(window, pid: Fixture.editor)
            harness.accessibility.notifyFocus(Fixture.editor)
            try await harness.settle()
        }
        let unknown = HumanFocus.unknown(frontApp: Fixture.editor)
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), unknown, .window(Fixture.b), unknown, .window(Fixture.a),
        ])
    }

    @Test func appWithoutAnyWindowIsKnownToHaveNoKeyWindow() async throws {
        harness.accessibility.setNoFocusedWindow(pid: Fixture.editor)
        harness.server.set([Fixture.infoPage])
        try await harness.activate(Fixture.editor)
        #expect(current == .noKeyWindow(frontApp: Fixture.editor))
    }

    @Test func appThatNamesNoWindowWhileOneIsOnScreenIsUnknown() async throws {
        harness.accessibility.setNoFocusedWindow(pid: Fixture.editor)
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(harness.accessibility.focusReads == 2)
        #expect(current == .unknown(frontApp: Fixture.editor))
    }

    @Test func exitOfTheFrontAppLeavesNothingAllowed() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.services.processExited(Fixture.browser)
        #expect(current == .window(Fixture.a))
        harness.services.processExited(Fixture.editor)
        #expect(focus.trail(since: mark).focuses == [.window(Fixture.a), .unknown(frontApp: nil)])
        #expect(!allows(Fixture.b) && !allows(Fixture.page))
    }

    @Test func borrowKeepsReportingTheWindowOfTheHuman() async throws {
        try await harness.activate(Fixture.editor)
        #expect(focus.beginBorrow() == Fixture.a)
        #expect(focus.beginBorrow() == nil)
        #expect(!focus.beginTakeover())
        let mark = focus.trail(since: nil).mark
        harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
        harness.accessibility.notifyFocus(Fixture.editor)
        #expect(current == .window(Fixture.a))
        try await harness.settle()
        #expect(current == .window(Fixture.a))

        harness.accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
        focus.endBorrow()
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    @Test func borrowDoesNotHideASwitchToAnotherApp() async throws {
        #expect(focus.beginBorrow() == nil, "an unknown window cannot be restored")
        try await harness.activate(Fixture.editor)
        #expect(focus.beginBorrow() == Fixture.a)
        try await harness.activate(Fixture.browser)
        #expect(current == .window(Fixture.page))
    }

    @Test func takeoverKeepsReportingWhereTheHumanWas() async throws {
        try await harness.activate(Fixture.editor)
        #expect(focus.beginTakeover())
        #expect(!focus.beginTakeover())
        let mark = focus.trail(since: nil).mark
        try await harness.activate(Fixture.browser)
        #expect(focus.trail(since: mark).focuses == [.window(Fixture.a)])

        #expect(!focus.endTakeover(), "the target came to the front")
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.browser), .window(Fixture.page),
        ])
    }

    @Test func takeoverThatMovesNothingSaysSoAndReadsAgain() async throws {
        try await harness.activate(Fixture.editor)
        #expect(focus.beginTakeover())
        let mark = focus.trail(since: nil).mark
        #expect(focus.endTakeover())
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
        #expect(focus.endTakeover(), "without a takeover it changes nothing")
        #expect(current == .window(Fixture.a))
    }

    @Test func takeoverMakesNoUnknownFocusKnown() async throws {
        #expect(focus.beginTakeover())
        try await harness.activate(Fixture.editor)
        #expect(current == .unknown(frontApp: nil))
    }
}
