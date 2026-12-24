import CoreGraphics
import Darwin
import SeatCore
import Synchronization
import Testing
@testable import SystemKit

struct WindowMatchingTests {
    private let listed = [Fixture.infoA, Fixture.infoB, Fixture.infoPage]

    private func match(
        _ window: AXWindow, among others: [AXWindow] = [], pid: Int32 = Fixture.editor, in listed: [WindowInfo]
    ) -> WindowMatch<WindowRef> {
        WindowMatching.window(for: window, among: [window] + others, pid: pid, in: listed)
    }

    @Test func twoWindowsOfOneProcessMapToTwoIdentifiers() {
        #expect(match(Fixture.shownA, among: [Fixture.shownB], in: listed) == .one(Fixture.a))
        #expect(match(Fixture.shownB, among: [Fixture.shownA], in: listed) == .one(Fixture.b))
        #expect(WindowMatching.accessibilityWindow(for: Fixture.b, among: [Fixture.shownA, Fixture.shownB], in: listed)
            == .one(Fixture.shownB))
    }

    @Test func identicalTitleAndFrameIsAmbiguousInBothDirections() {
        let twins = [Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, "A")]
        let other = Fixture.shown(9, Fixture.frameA, "A")
        #expect(match(Fixture.shownA, in: twins) == .ambiguous)
        #expect(match(Fixture.shownA, among: [other], in: [Fixture.infoA]) == .ambiguous, "two shown, one listed")
        #expect(WindowMatching.accessibilityWindow(for: Fixture.a, among: [Fixture.shownA, other], in: twins) == .ambiguous)
        // Accessibility shows one of the two, and nothing says which.
        #expect(WindowMatching.accessibilityWindow(for: Fixture.a, among: [Fixture.shownA], in: twins) == .ambiguous)
    }

    @Test(arguments: [nil, ""] as [String?])
    func unknownTitleNeverSettlesATie(_ title: String?) {
        let sameFrame = [Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.info(Fixture.b, Fixture.frameA, "A")]
        #expect(match(Fixture.shownA, in: sameFrame) == .ambiguous)
        let alone = [Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.infoB]
        #expect(match(Fixture.shownA, in: alone) == .one(Fixture.a))
    }

    @Test func titleFrameAndProcessMustAllFit() {
        let renamed = Fixture.shown(1, Fixture.frameA, "Other")
        let moved = Fixture.shown(1, Fixture.frameA.offsetBy(dx: 0, dy: 1), "A")
        #expect(match(renamed, in: listed) == .notFound)
        #expect(match(moved, in: listed) == .notFound)
        #expect(match(Fixture.shownA, pid: Fixture.browser, in: listed) == .notFound)
        #expect(match(Fixture.shownA, in: [Fixture.info(Fixture.a, .null, "A")]) == .notFound)
    }
}

struct WindowCatalogTests {
    let harness = Harness()
    var catalog: WindowCatalog { harness.catalog }

    @Test func windowMissingFromTheNextListingIsReportedClosedOnce() async throws {
        try catalog.windows()
        harness.server.set([Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        try catalog.windows()
        #expect(try await harness.closes().filter { $0 == Fixture.a }.count == 1)
    }

    @Test func missingListClosesNothing() async throws {
        try catalog.windows()
        harness.server.set(nil)
        #expect(throws: WindowCatalogError.listUnavailable) { try catalog.windows() }
        harness.server.set([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        harness.server.set([Fixture.infoA, Fixture.infoB])
        try catalog.windows()
        #expect(try await harness.closes().first == Fixture.page)
    }

    /// `startIsMissingOnce`: a listing in between does not name the start of the process.
    @Test(arguments: [false, true])
    func reusedNumbersInANewProcessCloseTheOldWindow(startIsMissingOnce: Bool) async throws {
        try catalog.windows()
        if startIsMissingOnce {
            harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", start: nil), Fixture.infoB, Fixture.infoPage])
            try catalog.windows()
        }
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", start: 2), Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        #expect(try await harness.closes().filter { $0 == Fixture.a }.count == 2, "the old window, then the new one")
    }

    @Test func processExitClosesItsWindowsOnly() async throws {
        try catalog.windows()
        harness.services.processExited(Fixture.editor)
        harness.server.set([Fixture.infoPage])
        try catalog.windows()
        let closed = try await harness.closes()
        #expect(Set(closed.prefix(2)) == [Fixture.a, Fixture.b])
        #expect(closed.dropFirst(2) == [Fixture.page])
    }

    @Test func watchedWindowIsReportedWhenItCloses() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        // Some apps keep a closed window for later; the server then lists it off screen.
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.infoB, Fixture.infoPage])
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(harness.accessibility.liveCloseObservations == 0)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

    /// `isKept`: the app keeps the closed window for later, so the server goes on listing it off screen.
    @Test(arguments: [false, true])
    func closeIsReportedWhenTheServerListsTheWindowALittleLonger(isKept: Bool) async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.accessibility.notifyClose(Fixture.shownA)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        let kept = Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false)
        harness.server.set([Fixture.infoB, Fixture.infoPage] + (isKept ? [kept] : []))
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

    @Test func closeIsBelievedWhenTheServerGivesNoList() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.server.set(nil)
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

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

    private func advanceThroughARecheck() async throws {
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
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

    /// B is on another Space, and the app still reports the old frame of A.
    @Test func windowThatIsNotOnScreenMatchesOnlyOneThatIsPutAway() throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil, bOnScreen: false)
        #expect(try catalog.match(Fixture.b) == .changed)
        harness.accessibility.putAway()
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shown(1, Fixture.frameA, nil)))
    }

    @Test func windowThatClosesBetweenListingAndMatchingIsClosed() async throws {
        // Listing 1 starts the watch, 2 is the match inside the lane, 3 confirms.
        harness.server.afterListing(1) { [server = harness.server] in server.set([Fixture.infoB, Fixture.infoPage]) }
        #expect(try await harness.watch(Fixture.a) == .closed)
        #expect(try await harness.closes().first == Fixture.a)
    }

    @Test func windowThatClosesAfterMatchingWithoutANotificationIsClosed() async throws {
        harness.server.afterListing(2) { [server = harness.server] in server.set([Fixture.infoB, Fixture.infoPage]) }
        #expect(try await harness.watch(Fixture.a) == .closed)
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    @Test func windowThatClosesWhileTheWatchStartsIsClosed() async throws {
        // The server still lists the window, off screen, so only the notification tells.
        harness.server.afterListing(2) { [server = harness.server] in
            server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.infoB, Fixture.infoPage])
        }
        harness.accessibility.closeOnObserve()
        #expect(try await harness.watch(Fixture.a) == .closed)
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    @Test func lateCloseOfAnOldWindowDoesNotCloseItsSuccessor() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.server.set([Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        harness.server.set([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        harness.accessibility.notifyClose(Fixture.shownA)
        harness.server.set([Fixture.infoA, Fixture.infoPage])
        try catalog.windows()
        #expect(try await harness.closes().filter { $0.pid == Fixture.editor } == [Fixture.a, Fixture.b, Fixture.a])
    }

    @Test func twinWindowsCannotBeWatched() async throws {
        let twin = Fixture.shown(9, Fixture.frameA, "A")
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, "A")])
        harness.accessibility.setWindows([Fixture.shownA, twin], pid: Fixture.editor)
        #expect(try await harness.watch(Fixture.a) == .ambiguous)
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    /// The app shows only A, still where B is listed. Watching its element would end the lease of B
    /// when A closes.
    @Test func windowThatMovesDuringTheMatchIsNotWatchedAsAnother() async throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil)
        harness.server.afterListing(2) { [accessibility = harness.accessibility] in
            accessibility.setWindows([Fixture.shown(1, Fixture.frameB, nil)], pid: Fixture.editor)
        }
        let watch = Task { try await catalog.watch(Fixture.b) }
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await within { try await watch.value } == .unavailable)
        #expect(harness.accessibility.liveCloseObservations == 0)
    }

    @Test func windowThatStoppedMovingIsWatched() async throws {
        let old = Fixture.shown(1, Fixture.frameA.offsetBy(dx: 40, dy: 0), "A")
        harness.accessibility.setWindows([old, Fixture.shownB], pid: Fixture.editor)
        harness.server.afterListing(2) { [accessibility = harness.accessibility] in
            accessibility.setWindows([Fixture.shownA, Fixture.shownB], pid: Fixture.editor)
        }
        let watch = Task { try await catalog.watch(Fixture.a) }
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await within { try await watch.value } == .watching)
    }

    @Test func windowThatKeepsMovingIsGivenUpAfterTheLastRetry() async throws {
        for listing in 2...4 {
            harness.server.afterListing(listing) { [accessibility = harness.accessibility] in
                let frame = Fixture.frameA.offsetBy(dx: CGFloat(listing) * 40, dy: 0)
                accessibility.setWindows([Fixture.shown(1, frame, "A")], pid: Fixture.editor)
            }
        }
        let watch = Task { try await catalog.watch(Fixture.a) }
        for delay in WindowCatalog.watchRetryDelays {
            try await harness.clock.waitForSleeper(in: delay)
            harness.clock.advance(by: delay)
        }
        #expect(try await within { try await watch.value } == .unavailable)
        #expect(harness.clock.sleeperCount == 0)
    }

    @Test func hungProcessLeavesTheWatchUnavailable() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        defer { blocker.open() }
        let watch = Task { try await catalog.watch(Fixture.a) }
        try await blocker.entered()
        try await harness.clock.waitForSleepers(1)
        #expect(try await harness.watch(Fixture.page) == .watching)
        harness.clock.advance(by: .seconds(2))
        #expect(try await within { try await watch.value } == .unavailable)
    }

    @Test func processExitDuringAHungCallEndsTheWatchAtOnce() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        defer { blocker.open() }
        let watch = Task { try await catalog.watch(Fixture.a) }
        try await blocker.entered()
        harness.services.processExited(Fixture.editor)
        #expect(try await within { try await watch.value } == .closed)
    }

    @Test func processStartTellsProcessesApart() {
        #expect(LiveWindowServer.processStart(getpid()) != nil)
        #expect(LiveWindowServer.processStart(getpid()) != LiveWindowServer.processStart(getppid()))
        #expect(LiveWindowServer.processStart(-1) == nil)
    }
}
