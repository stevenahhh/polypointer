import Darwin
import SeatCore
import Testing
@testable import SystemKit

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

    @Test func aWindowThatItsAppKeepsIsTheSameOneAndALaterOneWithItsNumberIsNot() async throws {
        let all = [Fixture.infoA, Fixture.infoB, Fixture.infoPage]
        func identity() throws -> UInt64 {
            try catalog.windows()
            return try #require(catalog.identity(of: Fixture.a))
        }
        #expect(try await harness.watch(Fixture.a) == .watching)
        let first = try identity(), other = catalog.identity(of: Fixture.b)
        #expect(first != other)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", start: nil, onScreen: false), Fixture.infoB, Fixture.infoPage])
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
        #expect(try identity() == first, "closed, but still listed")
        harness.server.set(all)
        #expect(try identity() == first)

        harness.server.set([Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        #expect(catalog.identity(of: Fixture.a) == nil)
        harness.server.set(all)
        let second = try identity()
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", start: 2), Fixture.infoB, Fixture.infoPage])
        let third = try identity()
        harness.services.processExited(Fixture.editor)
        #expect(catalog.identity(of: Fixture.a) == nil)
        #expect(try Set([first, second, third, identity()]).count == 4)
        #expect(catalog.identity(of: Fixture.page) != nil)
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

    /// B is on another Space, and the app still reports the old frame of A.
    @Test func windowThatIsNotOnScreenMatchesOnlyOneThatIsPutAway() throws {
        harness.stack(title: nil)
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, nil)], pid: Fixture.editor)
        harness.serverMovesA(title: nil, bOnScreen: false)
        #expect(try catalog.match(Fixture.b) == .changed)
        harness.accessibility.putAway()
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shown(1, Fixture.frameA, nil)))
    }

    /// As measured right after a start: while a window opens, the window server lists it a little smaller, and
    /// the app names its final frame already.
    @Test func windowThatIsStillOpeningIsNotYetKnown() throws {
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA.insetBy(dx: 3, dy: 3), "A"), Fixture.infoB, Fixture.infoPage])
        #expect(try catalog.match(Fixture.a) == .changed)
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shownB))
        harness.server.set([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
    }

    @Test func windowThatIsNotOnScreenOrNotListedIsNotFound() throws {
        harness.accessibility.setWindows([Fixture.shownB], pid: Fixture.editor)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.infoB, Fixture.infoPage])
        #expect(try catalog.match(Fixture.a) == .notFound)
        harness.server.set([Fixture.infoB, Fixture.infoPage])
        #expect(try catalog.match(Fixture.a) == .notFound)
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

    @Test func processStartTellsProcessesApart() {
        #expect(LiveWindowServer.processStart(getpid()) != nil)
        #expect(LiveWindowServer.processStart(getpid()) != LiveWindowServer.processStart(getppid()))
        #expect(LiveWindowServer.processStart(-1) == nil)
    }
}
