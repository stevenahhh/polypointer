import CoreGraphics
import SeatCore
import Testing
@testable import SystemKit

struct WindowWatchTests {
    let harness = Harness()
    var catalog: WindowCatalog { harness.catalog }

    @Test func watchedWindowIsReportedWhenItCloses() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        // Some apps keep a closed window for later; the server then lists it off screen.
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.infoB, Fixture.infoPage])
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(harness.accessibility.liveCloseObservations == 0)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

    @Test func aReportedCloseIsForgottenWhenTheWindowTurnsOutToBeOpen() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        #expect(!catalog.isCloseReported(Fixture.a))
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(catalog.isCloseReported(Fixture.a) && !catalog.isCloseReported(Fixture.b))
        try await harness.clock.advance(through: WindowCatalog.watchRetryDelays)
        try await within { [catalog] in while catalog.isCloseReported(Fixture.a) { await Task.yield() } }
        #expect(!catalog.mayBeClosed(Fixture.a))
    }

    @Test func onlyResizesOfAWatchedWindowAreCounted() async throws {
        harness.accessibility.notifyResize(Fixture.shownA)
        #expect(catalog.resizes(of: Fixture.a) == 0)
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.accessibility.notifyResize(Fixture.shownA)
        harness.accessibility.notifyResize(Fixture.shownA)
        #expect(catalog.resizes(of: Fixture.a) == 2 && catalog.resizes(of: Fixture.b) == 0)
        try catalog.windows()
        #expect(catalog.resizes(of: Fixture.a) == 2)
    }

    @Test func anAppThatDoesNotReportResizesIsWatchedAllTheSame() async throws {
        harness.accessibility.refuseResizeObservers()
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(harness.accessibility.liveCloseObservations == 0)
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

    @Test func windowThatIsStillOpeningIsWatchedOnceItIsOpen() async throws {
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA.insetBy(dx: 3, dy: 3), "A"), Fixture.infoB, Fixture.infoPage])
        async let watch = harness.watch(Fixture.a)
        try await harness.clock.waitForSleeper(in: .milliseconds(100))
        harness.server.set([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
        harness.clock.advance(by: .milliseconds(100))
        #expect(try await watch == .watching)
    }

    @Test func closeIsBelievedWhenTheServerGivesNoList() async throws {
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.server.set(nil)
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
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
        try await harness.clock.advance(through: WindowCatalog.watchRetryDelays)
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
        try await harness.clock.advance(through: WindowCatalog.watchRetryDelays)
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
}
