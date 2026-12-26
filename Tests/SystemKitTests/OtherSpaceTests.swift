import CoreGraphics
import SeatCore
import Testing
@testable import SystemKit

/// The person works in a full-screen app, which is a Space of its own: the window server still lists the windows of the
/// editor, off screen, and the editor names none of them, but the elements it named before go on answering.
struct OtherSpaceTests {
    let harness = Harness()
    var catalog: WindowCatalog { harness.catalog }

    /// Every window of the editor is off screen, and the editor names none.
    func showOtherSpace(title: String? = "A", frame: CGRect = Fixture.frameA) {
        harness.server.set([
            Fixture.info(Fixture.a, frame, title, onScreen: false), Fixture.info(Fixture.b, Fixture.frameB, "B", onScreen: false),
            Fixture.infoPage,
        ])
        harness.accessibility.showOtherSpace(pid: Fixture.editor)
    }

    @Test func aWindowThatWasMatchedStaysMatchedWhileAnotherSpaceIsShown() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        #expect(try catalog.match(Fixture.b) == .notFound, "never matched")
        #expect(try catalog.match(Fixture.page) == .one(Fixture.shownPage), "another app on screen")
    }

    @Test func aWindowThatNeverWasOnScreenWaitsToBeShownOnce() throws {
        showOtherSpace()
        #expect(try catalog.match(Fixture.a) == .notFound)
        try catalog.windows()
        #expect(catalog.isWaitingToBeShown(Fixture.a) && catalog.isWaitingToBeShown(Fixture.b))
        #expect(!catalog.isWaitingToBeShown(Fixture.page), "on screen")
        harness.server.set([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
        harness.accessibility.setWindows([Fixture.shownA, Fixture.shownB], pid: Fixture.editor)
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        try catalog.windows()
        #expect(!catalog.isWaitingToBeShown(Fixture.a) && catalog.isWaitingToBeShown(Fixture.b))
    }

    @Test func aWindowIsWatchedWhileAnotherSpaceIsShown() async throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.accessibility.notifyClose(Fixture.shownA)
        #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
    }

    @Test func aRememberedElementThatNoLongerAnswersMatchesNothing() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        harness.accessibility.destroy(Fixture.shownA)
        #expect(try catalog.match(Fixture.a) == .notFound)
    }

    @Test func aWindowThatTheServerStopsListingIsForgotten() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        harness.server.set([Fixture.infoB, Fixture.infoPage])
        try catalog.windows()
        showOtherSpace()
        #expect(try catalog.match(Fixture.a) == .notFound, "the window of that number is a new one")
        try catalog.windows()
        #expect(catalog.isWaitingToBeShown(Fixture.a))
    }

    @Test(arguments: ["Other", nil] as [String?])
    func aRememberedElementThatDisagreesWithTheServerMatchesNothingExceptByAnUnknownTitle(title: String?) throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace(title: "A")
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, title)], pid: Fixture.editor)
        harness.accessibility.showOtherSpace(pid: Fixture.editor)
        let isUnknown = title == nil
        #expect(try catalog.match(Fixture.a) == (isUnknown ? .one(Fixture.shown(1, Fixture.frameA, nil)) : .notFound))
    }

    @Test func aRememberedElementThatMovedMatchesNothing() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameB, "A")], pid: Fixture.editor)
        harness.accessibility.showOtherSpace(pid: Fixture.editor)
        #expect(try catalog.match(Fixture.a) == .notFound)
    }

    @Test func aMinimizedWindowIsNotMatchedByItsRememberedElement() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        showOtherSpace()
        harness.accessibility.putAway()
        #expect(try catalog.match(Fixture.a) == .notFound)
    }

    @Test func aTabThatIsNotSelectedAnymoreIsNotMatchedByItsRememberedElement() throws {
        harness.showTabs()
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        harness.showTabs(selectsB: true)
        #expect(try catalog.match(Fixture.a) == .notFound)
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shown(2, Fixture.frameA, "B")))
    }

    @Test func twoWindowsWithOneTitleAndFrameAreAmbiguousAsOnScreen() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shownB))
        harness.accessibility.setWindows([Fixture.shown(1, Fixture.frameA, "T"), Fixture.shown(2, Fixture.frameA, "T")], pid: Fixture.editor)
        harness.server.set([
            Fixture.info(Fixture.a, Fixture.frameA, "T", onScreen: false), Fixture.info(Fixture.b, Fixture.frameA, "T", onScreen: false),
        ])
        harness.accessibility.showOtherSpace(pid: Fixture.editor)
        #expect(try catalog.match(Fixture.a) == .ambiguous)
        #expect(try catalog.match(Fixture.b) == .ambiguous)
    }

    @Test func anElementThatTheAppNamesWinsOverARememberedOne() throws {
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        let replacement = Fixture.shown(9, Fixture.frameA, "A")
        harness.accessibility.setWindows([replacement], pid: Fixture.editor)
        harness.server.set([Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.infoPage])
        harness.accessibility.putAway()
        #expect(try catalog.match(Fixture.a) == .one(replacement))
    }

    @Test func learningMatchesTheWindowsOnScreenSoThatTheyStayKnown() async throws {
        #expect(!catalog.isWaitingToBeShown(Fixture.a))
        try await within { await catalog.learn().value }
        showOtherSpace()
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        #expect(try catalog.match(Fixture.b) == .one(Fixture.shownB))
    }

    @Test func learningDoesNotWaitForAnAppThatHangs() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        defer { blocker.open() }
        let round = catalog.learn()
        try await blocker.entered()
        try await harness.clock.waitForSleeper(in: WindowCatalog.learnTimeout)
        harness.clock.advance(by: WindowCatalog.learnTimeout)
        try await within { await round.value }
        harness.server.set([
            Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: false), Fixture.info(Fixture.page, Fixture.framePage, "Page", onScreen: false),
        ])
        harness.accessibility.showOtherSpace(pid: Fixture.browser)
        #expect(try catalog.match(Fixture.page) == .one(Fixture.shownPage), "the other app was learned")
        #expect(catalog.isWaitingToBeShown(Fixture.a), "the one that hung was not")
    }

    @Test func aRoundThatRunsIsTheOneThatAskingAgainReturns() async throws {
        let blocker = harness.accessibility.hang(Fixture.editor)
        defer { blocker.open() }
        let first = catalog.learn()
        try await blocker.entered()
        let second = catalog.learn()
        #expect(first == second)
        harness.clock.advance(by: WindowCatalog.learnTimeout)
        try await within { await first.value }
    }
}
