import CoreGraphics
import SeatCore
import Synchronization
import Testing
@testable import SystemKit

/// Window A of the editor is the selected tab and B an unselected one, unless a test says otherwise.
struct WindowTabsTests {
    enum Doubt: CaseIterable {
        case noTabBar, tabsInsideTheWindow, twinOnAnotherSpace, unknownTitle, noAnswer, minimizedTwin
    }

    let harness = Harness()
    var catalog: WindowCatalog { harness.catalog }

    private func isUnselected(_ window: WindowRef) async throws -> Bool {
        try await within { await catalog.isUnselectedTab(window) }
    }

    @Test func tabsOfOneWindowAreKnownFromItsTabBar() async throws {
        harness.showTabs()
        #expect(try await isUnselected(Fixture.b))
        #expect(try await !isUnselected(Fixture.a))
        #expect(try await within { await catalog.otherTabs(of: Fixture.a) } == [Fixture.b])
        #expect(try await within { await catalog.otherTabs(of: Fixture.b) } == [Fixture.a])
        #expect(try await within { await catalog.otherTabs(of: Fixture.page) } == [])
    }

    @Test(arguments: Doubt.allCases)
    func whatIsNotCertainIsNotCalledATab(_ doubt: Doubt) async throws {
        harness.showTabs()
        let hidden = Fixture.info(Fixture.b, Fixture.frameA, "B", onScreen: false)
        let twin = Fixture.info(WindowRef(pid: Fixture.editor, windowID: 7), Fixture.frameA, "B", onScreen: false)
        switch doubt {
        case .noTabBar: harness.accessibility.setTabs([], of: Fixture.shownA)
        case .tabsInsideTheWindow:
            harness.accessibility.setTabs([Harness.tab("General", true), Harness.tab("B", false)], of: Fixture.shownA)
        case .twinOnAnotherSpace: harness.server.set([Fixture.infoA, hidden, twin])
        case .unknownTitle: harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameA, nil, onScreen: false)])
        case .noAnswer: harness.accessibility.stopAnswering(pid: Fixture.editor)
        case .minimizedTwin:
            harness.accessibility.setWindows(
                [Fixture.shownA, Fixture.shown(7, Fixture.frameA, "B")], pid: Fixture.editor)
        }
        #expect(try await !isUnselected(Fixture.b))
        #expect(try await within { await catalog.otherTabs(of: Fixture.a) } == [])
    }

    @Test func tabsWithOneTitleStayAmbiguous() async throws {
        harness.showTabs(titleOfB: "A")
        #expect(try catalog.match(Fixture.a) == .ambiguous)
        #expect(try catalog.match(Fixture.b) == .ambiguous)
        #expect(try await isUnselected(Fixture.b))
    }

    /// The person selected B. The app shows it already, but the window server still lists A on screen, so
    /// a match of A would send the action meant for A into B.
    @Test func aLateWindowServerDoesNotPairATabWithTheElementOfAnother() throws {
        harness.showTabs(titleOfB: "A")
        let front = Fixture.shown(2, Fixture.frameA, "A")
        harness.accessibility.setWindows([front], pid: Fixture.editor)
        harness.accessibility.setTabs([Harness.tab("A", false), Harness.tab("A", true)], of: front)
        #expect(try catalog.match(Fixture.a) == .ambiguous)
    }

    /// The person moved the window while A was selected, and then selected B. The window server still
    /// lists A at the place where the app shows B already, and B where it was before the move.
    @Test(arguments: ["A", nil] as [String?])
    func aMovedTabIsNotTakenForAnotherThatMayHaveItsTitle(_ listedTitle: String?) throws {
        let front = Fixture.shown(2, Fixture.frameB, "A")
        harness.server.set([
            Fixture.info(Fixture.a, Fixture.frameB, listedTitle), Fixture.info(Fixture.b, Fixture.frameA, listedTitle, onScreen: false),
        ])
        harness.accessibility.setWindows([front], pid: Fixture.editor)
        harness.accessibility.setFocused(front, pid: Fixture.editor)
        harness.accessibility.setTabs([Harness.tab("A", false), Harness.tab("A", true)], of: front)
        #expect(try catalog.match(Fixture.a) == .ambiguous)
        #expect(try catalog.focus(of: Fixture.editor).focus == nil)
    }

    /// The same, when the tab bar does not tell: tabs with names of their own, or a window without a title.
    @Test(arguments: ["A", nil] as [String?])
    func aTabIsNotTakenForAnotherWhateverTheTabsAreCalled(_ shownTitle: String?) throws {
        let front = Fixture.shown(2, Fixture.frameA, shownTitle)
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameB, shownTitle ?? "", onScreen: false)])
        harness.accessibility.setWindows([front], pid: Fixture.editor)
        harness.accessibility.setFocused(front, pid: Fixture.editor)
        harness.accessibility.setTabs([Harness.tab("One", false), Harness.tab("Two", true)], of: front)
        #expect(try catalog.match(Fixture.a) == .ambiguous)
        #expect(try catalog.focus(of: Fixture.editor).focus == nil)
    }

    /// The person goes back to A right after the app answered for the second time, and B has no tab bar then.
    @Test func aSwitchBackDuringTheMatchDoesNotHideTheTabBar() throws {
        let front = Fixture.shown(2, Fixture.frameA, "A")
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameB, "A", onScreen: false)])
        harness.accessibility.setWindows([front], pid: Fixture.editor)
        harness.accessibility.setTabs([Harness.tab("A", false), Harness.tab("A", true)], of: front)
        let reads = Atomic(0)
        harness.accessibility.afterEachCall { [accessibility = harness.accessibility] in
            if reads.add(1, ordering: .relaxed).newValue == 2 { accessibility.setTabs([], of: front) }
        }
        #expect(try catalog.match(Fixture.a) == .ambiguous)
    }

    /// AppKit keeps hidden windows without a title, and they must not make every tab ambiguous.
    @Test func theSelectedTabIsMatchedBesideHiddenWindowsWithoutATitle() throws {
        harness.showTabs()
        let untitled = Fixture.info(WindowRef(pid: Fixture.editor, windowID: 7), Fixture.framePage, "", onScreen: false)
        harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameB, "B", onScreen: false), untitled])
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
    }

    @Test func aTabBarThatChangesDuringTheQuestionSettlesNothing() async throws {
        harness.showTabs()
        let reads = Atomic(0)
        harness.accessibility.afterEachCall { [accessibility = harness.accessibility] in
            let isSecond = reads.add(1, ordering: .relaxed).newValue == 2
            if isSecond { accessibility.setTabs([], of: Fixture.shownA) }
        }
        #expect(try await !isUnselected(Fixture.b))
    }

    /// The person selects B, and the app gives up the element of A. Otherwise A closed,
    /// and the app keeps it for later.
    @Test(arguments: [true, false])
    func onlyATabThatClosedIsReportedClosed(isTab: Bool) async throws {
        harness.showTabs()
        #expect(try await harness.watch(Fixture.a) == .watching)
        harness.showTabs(selectsB: true)
        if !isTab { harness.accessibility.setTabs([], of: Fixture.shown(2, Fixture.frameA, "B")) }
        harness.accessibility.notifyClose(Fixture.shownA)
        guard isTab else {
            try await harness.clock.waitForSleeper(in: .milliseconds(100))
            harness.clock.advance(by: .milliseconds(100))
            #expect(try await harness.next(of: catalog.closedWindows) == Fixture.a)
            return
        }
        try await harness.clock.advance(through: WindowCatalog.watchRetryDelays)
        #expect(try await harness.next(of: catalog.lostWatches) == Fixture.a)
        #expect(try await harness.watch(Fixture.a) == .unselectedTab)
        harness.showTabs()
        #expect(try await harness.watch(Fixture.a) == .watching)
        #expect(try await harness.closes().count { $0 == Fixture.a } == 1, "only at the end, when nothing is listed")
    }
}
