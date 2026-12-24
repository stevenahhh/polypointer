import CoreGraphics
import SeatCore
import Synchronization
import Testing
@testable import SystemKit

/// Window A of the editor is the selected tab and B an unselected one, unless a test says otherwise.
struct WindowTabsTests {
    enum Doubt: CaseIterable {
        case noTabBar, tabsInsideTheWindow, twinOnAnotherSpace, unknownTitle, otherFrame, noAnswer, minimizedTwin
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
        case .otherFrame: harness.server.set([Fixture.infoA, Fixture.info(Fixture.b, Fixture.frameB, "B", onScreen: false)])
        case .noAnswer: harness.accessibility.stopAnswering(pid: Fixture.editor)
        case .minimizedTwin:
            harness.accessibility.setWindows(
                [Fixture.shownA, Fixture.shown(7, Fixture.frameA, "B")], pid: Fixture.editor)
        }
        #expect(try await !isUnselected(Fixture.b))
        #expect(try await within { await catalog.otherTabs(of: Fixture.a) } == [])
    }

    /// Without the tab bar both would be ambiguous.
    @Test func tabsWithOneTitleAreToldApartBySelection() async throws {
        harness.showTabs(titleOfB: "A")
        #expect(try catalog.match(Fixture.a) == .one(Fixture.shownA))
        #expect(try catalog.match(Fixture.b) == .notFound)
        #expect(try await isUnselected(Fixture.b))
        harness.accessibility.setTabs([], of: Fixture.shownA)
        #expect(try catalog.match(Fixture.a) == .ambiguous)
    }

    @Test func aTabBarThatChangesDuringTheMatchSettlesNothing() throws {
        harness.showTabs(titleOfB: "A")
        let reads = Atomic(0)
        harness.accessibility.afterEachCall { [accessibility = harness.accessibility] in
            let isSecond = reads.add(1, ordering: .relaxed).newValue == 2
            if isSecond { accessibility.setTabs([], of: Fixture.shownA) }
        }
        #expect(try catalog.match(Fixture.a) == .changed)
    }
}
