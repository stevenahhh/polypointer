import CoreGraphics
import Darwin
import SeatCore
import Testing
@testable import SystemKit

struct WindowMatchingTests {
    private let listed = [Fixture.infoA, Fixture.infoB, Fixture.infoPage]

    @Test func twoWindowsOfOneProcessMapToTwoIdentifiers() {
        #expect(WindowMatching.window(for: Fixture.shownA, pid: Fixture.editor, in: listed) == .one(Fixture.a))
        #expect(WindowMatching.window(for: Fixture.shownB, pid: Fixture.editor, in: listed) == .one(Fixture.b))
        #expect(WindowMatching.accessibilityWindow(for: Fixture.b, among: [Fixture.shownA, Fixture.shownB], in: listed)
            == .one(Fixture.shownB))
    }

    @Test func identicalTitleAndFrameIsAmbiguousInBothDirections() {
        let twins = [Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, "A")]
        let other = Fixture.shown(9, Fixture.frameA, "A")
        #expect(WindowMatching.window(for: Fixture.shownA, pid: Fixture.editor, in: twins) == .ambiguous)
        #expect(WindowMatching.accessibilityWindow(for: Fixture.a, among: [Fixture.shownA, other], in: twins) == .ambiguous)
        // Accessibility shows one of the two, and nothing says which.
        #expect(WindowMatching.accessibilityWindow(for: Fixture.a, among: [Fixture.shownA], in: twins) == .ambiguous)
    }

    @Test(arguments: [nil, ""] as [String?])
    func unknownTitleNeverSettlesATie(_ title: String?) {
        let sameFrame = [Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.info(Fixture.b, Fixture.frameA, "A")]
        #expect(WindowMatching.window(for: Fixture.shownA, pid: Fixture.editor, in: sameFrame) == .ambiguous)
        let alone = [Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.infoB]
        #expect(WindowMatching.window(for: Fixture.shownA, pid: Fixture.editor, in: alone) == .one(Fixture.a))
    }

    @Test func titleFrameAndProcessMustAllFit() {
        let renamed = Fixture.shown(1, Fixture.frameA, "Other")
        let moved = Fixture.shown(1, Fixture.frameA.offsetBy(dx: 0, dy: 1), "A")
        #expect(WindowMatching.window(for: renamed, pid: Fixture.editor, in: listed) == .notFound)
        #expect(WindowMatching.window(for: moved, pid: Fixture.editor, in: listed) == .notFound)
        #expect(WindowMatching.window(for: Fixture.shownA, pid: Fixture.browser, in: listed) == .notFound)
        #expect(WindowMatching.window(
            for: Fixture.shownA, pid: Fixture.editor, in: [Fixture.info(Fixture.a, .null, "A")]) == .notFound)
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

    @Test func reusedNumbersInANewProcessCloseTheOldWindow() async throws {
        try catalog.windows()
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
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(harness.accessibility.liveCloseObservations == 0)
        #expect(try await harness.closes().first == Fixture.a)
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
        // The server still lists the window, so only the notification tells.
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
