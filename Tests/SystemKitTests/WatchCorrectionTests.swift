import SeatCore
import Synchronization
import Testing
@testable import SystemKit

/// A watch that follows the element of another window, or of more than one.
struct WatchCorrectionTests {
    let harness = Harness()
    var catalog: WindowCatalog { harness.catalog }

    /// The one case that matching leaves open: `watch(b)` follows the element of A.
    private func watchBThroughA() async throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil)
        #expect(try await harness.watch(Fixture.b) == .watching)
    }

    /// A closes, and the server lists only B, still on screen.
    private func closeA() async throws {
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil)])
        harness.accessibility.notifyClose(Fixture.shown(1, Fixture.frameA, nil))
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
    }

    private func advanceThroughARecheck() async throws {
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
    }

    @Test func closeOfAnotherWindowMovesTheWatchToTheRightOne() async throws {
        let shownB = Fixture.shown(2, Fixture.frameA, nil)
        try await watchBThroughA()
        harness.accessibility.setWindows([shownB], pid: Fixture.editor)
        let observed = harness.accessibility.nextCloseObservation(of: shownB)
        try await closeA()
        try await within { await observed.wait() }
        harness.server.set([])
        harness.accessibility.notifyClose(shownB)
        #expect(try await harness.closes() == [Fixture.a, Fixture.b])
    }

    @Test func watchThatCannotBeCorrectedIsReportedLost() async throws {
        try await watchBThroughA()
        harness.accessibility.setWindows([], pid: Fixture.editor)
        try await closeA()
        #expect(try await harness.next(of: catalog.lostWatches) == Fixture.b)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    @Test func laterMatchCorrectsAWrongWatch() async throws {
        let shownB = Fixture.shown(2, Fixture.frameA, nil)
        try await watchBThroughA()
        harness.appReportsMoveOfA(title: nil)
        let observed = harness.accessibility.nextCloseObservation(of: shownB)
        #expect(try catalog.match(Fixture.b) == .one(shownB))
        try await within { await observed.wait() }
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil)])
        harness.accessibility.notifyClose(Fixture.shown(1, Fixture.frameA, nil))
        harness.server.set([])
        harness.accessibility.notifyClose(shownB)
        #expect(try await harness.closes() == [Fixture.a, Fixture.b])
    }

    /// B closes, a new window opens at its frame, and the server still lists only B.
    @Test(arguments: [true, false])
    func successorOfAClosedWindowIsNotMatched(closeIsNotified: Bool) async throws {
        let shownB = Fixture.shown(2, Fixture.frameB, nil), successor = Fixture.shown(4, Fixture.frameB, nil)
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameB, nil)])
        harness.accessibility.setWindows([shownB], pid: Fixture.editor)
        #expect(try await harness.watch(Fixture.b) == .watching)
        #expect(try catalog.match(Fixture.b) == .one(shownB))
        harness.accessibility.setWindows([successor], pid: Fixture.editor)
        if closeIsNotified { harness.accessibility.notifyClose(shownB) }
        #expect(try catalog.match(Fixture.b) == .changed)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        harness.server.set([Fixture.info(WindowRef(pid: Fixture.editor, windowID: 4), Fixture.frameB, nil)])
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.b)
    }

    /// The watch follows B. A later match in the open case names the element of A, then B closes.
    /// `tradePlaces`: the app shows both windows, but reports late that they swapped their frames.
    @Test(arguments: [true, false])
    func closeIsNotLostWhenAWrongMatchFollowsARightWatch(tradePlaces: Bool) async throws {
        let shownA = Fixture.shown(1, Fixture.frameA, nil), shownB = Fixture.shown(2, Fixture.frameB, nil)
        let infoA = Fixture.info(Fixture.a, Fixture.frameA, nil)
        harness.server.set([infoA, Fixture.info(Fixture.b, Fixture.frameB, nil)])
        harness.accessibility.setWindows([shownA, shownB], pid: Fixture.editor)
        #expect(try await harness.watch(Fixture.b) == .watching)
        harness.server.set([
            Fixture.info(Fixture.a, tradePlaces ? Fixture.frameB : Fixture.framePage, nil),
            Fixture.info(Fixture.b, Fixture.frameA, nil),
        ])
        if !tradePlaces { harness.accessibility.setWindows([shownA], pid: Fixture.editor) }
        #expect(try catalog.match(Fixture.b) == (tradePlaces ? .one(shownA) : .changed))
        harness.server.set([infoA])
        harness.accessibility.notifyClose(shownB)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.b)
    }

    /// The wrong match is the latest one, and B was minimized before A closes.
    @Test func closeOfAnEarlierElementIsNoCloseOfAWindowOffScreen() async throws {
        let shownB = Fixture.shown(2, Fixture.frameA, nil)
        try await watchBThroughA()
        harness.appReportsMoveOfA(title: nil)
        #expect(try catalog.match(Fixture.b) == .one(shownB))
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil, onScreen: false)])
        harness.accessibility.setWindows([shownB], pid: Fixture.editor)
        harness.accessibility.putAway()
        let observed = harness.server.nextListing()
        harness.accessibility.notifyClose(Fixture.shown(1, Fixture.frameA, nil))
        try await within { await observed.wait() }
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        #expect(try await harness.closes() == [Fixture.a, Fixture.b], "b only now, by the listing")
    }

    /// The watch follows B, then a late app made a match take A for it. A closes while B is off screen:
    /// minimized, so that it is found again, or on another Space, so that it is not.
    @Test(arguments: [true, false])
    func closeIsNotBelievedWhileAnotherElementIsFollowed(isMinimized: Bool) async throws {
        let shownA = Fixture.shown(1, Fixture.frameA, nil), shownB = Fixture.shown(2, Fixture.frameB, nil)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, nil), Fixture.info(Fixture.b, Fixture.frameB, nil)])
        harness.accessibility.setWindows([shownA, shownB], pid: Fixture.editor)
        #expect(try await harness.watch(Fixture.b) == .watching)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameB, nil), Fixture.info(Fixture.b, Fixture.frameA, nil)])
        #expect(try catalog.match(Fixture.b) == .one(shownA))

        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil, onScreen: false)])
        harness.accessibility.setWindows(isMinimized ? [Fixture.shown(2, Fixture.frameA, nil)] : [], pid: Fixture.editor)
        if isMinimized { harness.accessibility.putAway() }
        harness.accessibility.notifyClose(shownA)
        #expect(harness.accessibility.liveCloseObservations == 1, "B is still followed")
        try await advanceThroughARecheck()
        if !isMinimized { #expect(try await harness.next(of: catalog.lostWatches) == Fixture.b) }
        #expect(try await harness.closes() == [Fixture.a, Fixture.b], "b only now, by the listing")
    }

    /// A and B are followed for B. B is destroyed during the last search of a recheck, which finds A.
    @Test func closeAtTheEndOfARecheckIsNotLost() async throws {
        let shownA = Fixture.shown(1, Fixture.frameA, nil), shownB = Fixture.shown(2, Fixture.frameA, nil)
        try await watchBThroughA()
        harness.appReportsMoveOfA(title: nil)
        #expect(try catalog.match(Fixture.b) == .one(shownB))
        harness.accessibility.setWindows([shownA], pid: Fixture.editor)
        #expect(try catalog.match(Fixture.b) == .changed, "the element of B is not shown")
        // Only the search asks the app from here on: once before its listing, once after it.
        let calls = Atomic<Int>(0)
        harness.accessibility.afterEachCall { [accessibility = harness.accessibility] in
            if calls.add(1, ordering: .relaxed).newValue == 2 { accessibility.notifyClose(shownB) }
        }
        try await advanceThroughARecheck()
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameB, nil)])
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.b)
    }

    /// The app gives B a new element again and again and goes on showing the old ones elsewhere.
    @Test func tooManyElementsEndTheWatchWithASignal() async throws {
        func shown(_ count: Int32) -> [AXWindow] {
            (1...count).map { Fixture.shown(10 + $0, $0 == count ? Fixture.frameB : Fixture.framePage, nil) }
        }
        let limit = Int32(WindowCatalog.maxFollowed)
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameB, nil)])
        harness.accessibility.setWindows(shown(1), pid: Fixture.editor)
        #expect(try await harness.watch(Fixture.b) == .watching)
        for count in 2...limit {
            harness.accessibility.setWindows(shown(count), pid: Fixture.editor)
            #expect(try catalog.match(Fixture.b) == .one(shown(count).last!))
        }
        harness.accessibility.setWindows(shown(limit + 1), pid: Fixture.editor)
        #expect(try catalog.match(Fixture.b) == .changed)
        #expect(harness.accessibility.liveCloseObservations == Int(limit), "none is dropped without a signal")
        try await advanceThroughARecheck()
        #expect(try await harness.next(of: catalog.lostWatches) == Fixture.b)
        #expect(harness.accessibility.liveCloseObservations == 0)
        #expect(try await harness.watch(Fixture.b) == .watching)
    }

    /// A new watch follows B while the close of A is rechecked, then B is minimized.
    @Test func watchDuringARecheckIsNotEndedByIt() async throws {
        let shownB = Fixture.shown(2, Fixture.frameA, nil)
        try await watchBThroughA()
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil)])
        harness.accessibility.setWindows([shownB], pid: Fixture.editor)
        harness.accessibility.notifyClose(Fixture.shown(1, Fixture.frameA, nil))
        #expect(try await harness.watch(Fixture.b) == .watching)
        harness.server.set([Fixture.info(Fixture.b, Fixture.frameA, nil, onScreen: false)])
        harness.accessibility.putAway()
        try await advanceThroughARecheck()
        #expect(harness.accessibility.liveCloseObservations == 1)
        try catalog.windows()
        #expect(try await harness.closes() == [Fixture.a, Fixture.b], "b only now, by the listing")
    }

    /// B is destroyed while its element is being followed, and the server lists it off screen. A is
    /// still followed, so the close is not certain, but it must not pass without a signal.
    @Test func closeDuringTheCorrectionIsNotLost() async throws {
        try await watchBThroughA()
        harness.appReportsMoveOfA(title: nil)
        harness.server.afterListing(4) { [server = harness.server] in
            server.set([Fixture.info(Fixture.b, Fixture.frameA, nil, onScreen: false)])
        }
        harness.accessibility.closeOnObserve()
        #expect(try catalog.match(Fixture.b) == .changed)
        // The recheck, and then the search, which asks again because B is neither on screen nor put away.
        try await advanceThroughARecheck()
        try await advanceThroughARecheck()
        #expect(try await harness.next(of: catalog.lostWatches) == Fixture.b)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

    @Test func correctionThatCannotFollowTheElementIsReportedLost() async throws {
        try await watchBThroughA()
        harness.appReportsMoveOfA(title: nil)
        harness.accessibility.refuseObservers()
        #expect(try catalog.match(Fixture.b) == .changed)
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        #expect(try await harness.next(of: catalog.lostWatches) == Fixture.b)
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shown(2, Fixture.frameA, nil)))
    }
}
