import CoreGraphics
import SeatCore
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
