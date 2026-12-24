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

    @Test func appThatNeverAnswersIsLeftUnknownWithNoTimerRunning() async throws {
        harness.accessibility.stopAnsweringFocus(pid: Fixture.editor)
        focus.appActivated(Fixture.editor)
        for delay in HumanFocusMonitor.retryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        try await harness.settle()
        #expect(harness.accessibility.focusReads == HumanFocusMonitor.retryDelays.count + 1)
        #expect(current == .unknown(frontApp: Fixture.editor))
        #expect(harness.clock.sleeperCount == 0)
    }

    @Test func windowsThatLookAlikeLeaveTheFocusUnknown() async throws {
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, "A")])
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(harness.accessibility.focusReads == 2, "one attempt reads before and after the listing")
        #expect(current == .unknown(frontApp: Fixture.editor))
        harness.server.set([Fixture.infoA, Fixture.infoB])
        harness.accessibility.notifyFocus(Fixture.editor)
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    @Test(arguments: [nil, "Untitled"] as [String?])
    func windowThatMovesBetweenReadAndListingIsNotTakenForAnother(title: String?) async throws {
        let mark = focus.trail(since: nil).mark
        harness.stack(title: title)
        harness.accessibility.duringNextFocusRead { [harness] in
            harness.serverMovesA(title: title)
            harness.appReportsMoveOfA(title: title)
        }
        focus.appActivated(Fixture.editor)
        try await harness.retry()
        #expect(focus.trail(since: mark).focuses == [
            .unknown(frontApp: nil), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    /// B is on another Space, so only the second read can tell that A moved.
    @Test func windowThatMovesIsNotTakenForOneTheAppDoesNotShow() async throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.accessibility.duringNextFocusRead { [harness] in
            harness.serverMovesA(title: nil)
        }
        harness.server.afterListing(1) { [harness] in
            harness.accessibility.setFocused(Fixture.shown(1, Fixture.frameB, nil), pid: Fixture.editor)
            harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameB, nil)], pid: Fixture.editor)
        }
        focus.appActivated(Fixture.editor)
        try await harness.retry()
        #expect(focus.trail(since: mark).focuses == [
            .unknown(frontApp: nil), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    @Test func windowThatMovesDuringARetryIsNotTakenForAnother() async throws {
        harness.stack(title: nil)
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        let mark = focus.trail(since: nil).mark
        harness.accessibility.duringNextFocusRead { [harness] in
            harness.serverMovesA(title: nil)
            harness.appReportsMoveOfA(title: nil)
        }
        harness.clock.advance(by: .milliseconds(100))
        try await harness.retry(after: .milliseconds(500))
        #expect(focus.trail(since: mark).focuses == [.unknown(frontApp: Fixture.editor), .window(Fixture.a)])
    }

    @Test func moveThatTheAppHasNotReportedYetIsNotTakenForAnotherWindow() async throws {
        harness.stack(title: nil)
        harness.serverMovesA(title: nil)
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
        harness.appReportsMoveOfA(title: nil)
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    /// B could only have the frame that the app still reports for A, but it is on another Space.
    @Test func windowThatIsNotOnScreenIsNeverTheKeyWindow() async throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil, bOnScreen: false)
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
        harness.appReportsMoveOfA(title: nil)
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    /// The app stops showing A, and B takes both its frame and the focus. The one listed window fits
    /// each time, but what was read changed.
    @Test func keyWindowThatChangesDuringTheListingDoesNotCount() async throws {
        let shownB = Fixture.shown(2, Fixture.frameA, nil)
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil)
        harness.server.afterListing(1) { [accessibility = harness.accessibility] in
            accessibility.setFocused(shownB, pid: Fixture.editor)
            accessibility.setWindows([shownB], pid: Fixture.editor)
        }
        focus.appActivated(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
    }

    /// An action of an agent holds the lane and causes several changes in the app of the human.
    @Test func layoutChangesWhileTheLaneIsBusyLeaveNoTrace() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        let clock = harness.clock
        try await within { [harness] in
            try await harness.lanes.withTurn(for: Fixture.editor, until: clock.now + .seconds(1)) { _ in
                harness.accessibility.notifyLayout(Fixture.editor)
                try await clock.waitForSleeper(in: .seconds(60))
                for _ in 0..<5 { harness.accessibility.notifyLayout(Fixture.editor) }
            }
        }
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [.window(Fixture.a)])
        #expect(harness.accessibility.focusReads == 4)
    }

    /// The same while the focus really moves: the visit must stay in the trail.
    @Test func focusChangeAmongLayoutChangesIsNotMissed() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        let clock = harness.clock
        try await within { [harness] in
            try await harness.lanes.withTurn(for: Fixture.editor, until: clock.now + .seconds(1)) { _ in
                harness.accessibility.notifyLayout(Fixture.editor)
                try await clock.waitForSleeper(in: .seconds(60))
                harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
                harness.accessibility.notifyFocus(Fixture.editor)
                harness.accessibility.notifyLayout(Fixture.editor)
                harness.accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
                harness.accessibility.notifyFocus(Fixture.editor)
                harness.accessibility.notifyLayout(Fixture.editor)
            }
        }
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    /// The documented limit: the app still reports the old frame of A and does not show B, although
    /// B is on screen at that frame.
    @Test func wrongAnswerIsCorrectedWhenTheMoveIsNotified() async throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil)
        try await harness.activate(Fixture.editor)
        #expect(current == .window(Fixture.b))
        harness.appReportsMoveOfA(title: nil)
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    @Test func layoutChangeThatConfirmsTheAnswerLeavesNoTrace() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.accessibility.notifyLayout(Fixture.editor)
        harness.accessibility.notifyLayout(Fixture.browser)
        try await harness.settle()
        #expect(harness.accessibility.focusReads == 4)
        #expect(focus.trail(since: mark).focuses == [.window(Fixture.a)])
    }

    @Test func layoutChangeThatDoesNotConfirmTheAnswerMakesItUnknown() async throws {
        try await harness.activate(Fixture.editor)
        harness.stack(title: nil)
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        #expect(current == .unknown(frontApp: Fixture.editor))
    }

    @Test func layoutChangeDuringACheckRepeatsIt() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.accessibility.duringNextFocusRead { [accessibility = harness.accessibility] in
            accessibility.notifyLayout(Fixture.editor)
        }
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [.window(Fixture.a)])
        #expect(harness.accessibility.focusReads == 6)
    }

    /// Notifications that keep coming must not postpone the end of an answer that no check confirms.
    @Test func unconfirmedWindowBecomesUnknownDuringADrag() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.stack(title: nil)
        harness.server.afterListing(2) { [accessibility = harness.accessibility] in
            accessibility.notifyLayout(Fixture.editor)
        }
        harness.server.afterListing(3) { [harness] in
            harness.accessibility.notifyLayout(Fixture.editor)
            harness.serverMovesA(title: nil)
            harness.appReportsMoveOfA(title: nil)
        }
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    /// The answer read during a change can be the wrong one, so only a known window survives it.
    @Test func differentAnswerReadDuringAChangeIsNotAccepted() async throws {
        try await harness.activate(Fixture.editor)
        let mark = focus.trail(since: nil).mark
        harness.accessibility.setFocused(Fixture.shownB, pid: Fixture.editor)
        harness.server.afterListing(2) { [accessibility = harness.accessibility] in
            accessibility.notifyLayout(Fixture.editor)
        }
        harness.server.afterListing(3) { [accessibility = harness.accessibility] in
            accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
            accessibility.notifyLayout(Fixture.editor)
        }
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(focus.trail(since: mark).focuses == [
            .window(Fixture.a), .unknown(frontApp: Fixture.editor), .window(Fixture.a),
        ])
    }

    /// The key window is on another Space until every retry has failed. No app reports its return.
    @Test func unknownWindowIsFoundWhenItsSpaceComesUp() async throws {
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false)])
        try await giveUp()
        harness.server.set([Fixture.infoA])
        focus.spaceChanged()
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    @Test func unknownWindowIsFoundWhenALaterChangeSettlesIt() async throws {
        harness.stack(title: nil)
        try await giveUp()
        harness.serverMovesA(title: nil)
        harness.appReportsMoveOfA(title: nil)
        harness.accessibility.notifyLayout(Fixture.editor)
        try await harness.settle()
        #expect(current == .window(Fixture.a))
    }

    @Test func unknownWindowIsFoundWhenItsLookAlikeCloses() async throws {
        harness.stack(title: nil)
        try await giveUp()
        #expect(harness.accessibility.liveCloseObservations == 2)
        let remaining = Fixture.shown(1, Fixture.frameA, nil)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, nil)])
        harness.accessibility.setWindows([remaining], pid: Fixture.editor)
        harness.accessibility.notifyClose(Fixture.shown(2, Fixture.frameA, nil))
        try await harness.settle()
        #expect(current == .window(Fixture.a))
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    /// Activates the editor and lets every retry fail.
    private func giveUp() async throws {
        focus.appActivated(Fixture.editor)
        for delay in HumanFocusMonitor.retryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        try await harness.settle()
        #expect(current == .unknown(frontApp: Fixture.editor))
        #expect(harness.clock.sleeperCount == 0)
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
}
