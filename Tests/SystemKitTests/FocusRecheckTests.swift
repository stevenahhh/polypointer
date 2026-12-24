import SeatCore
import Testing
@testable import SystemKit

/// Answers that are checked again: after a change of the layout, and while the window is unknown.
struct FocusRecheckTests {
    let harness = Harness()
    var focus: HumanFocusMonitor { harness.focus }

    private var current: HumanFocus { focus.trail(since: nil).current }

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
}
