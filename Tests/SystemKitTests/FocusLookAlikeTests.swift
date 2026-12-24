import SeatCore
import Testing
@testable import SystemKit

/// Windows of one app that can be taken for each other, most of them while one moves.
struct FocusLookAlikeTests {
    let harness = Harness()
    var focus: HumanFocusMonitor { harness.focus }

    private var current: HumanFocus { focus.trail(since: nil).current }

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
}
