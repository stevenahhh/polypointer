import CoreGraphics
import SeatCore
import Testing
@testable import SystemKit

/// What macOS 27 said about two real tabs, taken from a log of `ProbeDriver catalog tabs`. A hidden tab
/// stays where it was shown last. "Late" is the first look after a step: the app has done it, and the
/// window server still lists the state before.
struct RealTabsTests {
    struct Listed: Sendable {
        let frame: CGRect
        let isOnScreen: Bool
    }

    struct Step: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// Nil when the app does not show the window.
        let shownB: CGRect?
        let shownC: CGRect?
        let hasTabBar: Bool
        let b: Listed
        let c: Listed
        var matched: Set<String> = []
        var unselected: Set<String> = []
    }

    private static func frame(_ x: Double, _ y: Double, _ height: Double = 424) -> CGRect {
        CGRect(x: x, y: y, width: 420, height: height)
    }

    private static func on(_ frame: CGRect) -> Listed { Listed(frame: frame, isOnScreen: true) }
    private static func off(_ frame: CGRect) -> Listed { Listed(frame: frame, isOnScreen: false) }

    private static let aloneB = frame(180, 159, 388), aloneC = frame(640, 159, 388)
    private static let joined = frame(180, 159), moved = frame(140, 199), neverShown = frame(640, 159)

    static let steps = [
        Step(testDescription: "opening", shownB: aloneB, shownC: aloneC, hasTabBar: false,
             b: on(CGRect(x: 183, y: 162, width: 414, height: 382)), c: on(CGRect(x: 643, y: 162, width: 414, height: 382))),
        Step(testDescription: "before", shownB: aloneB, shownC: aloneC, hasTabBar: false, b: on(aloneB), c: on(aloneC),
             matched: ["B", "C"]),
        Step(testDescription: "joined, late", shownB: joined, shownC: nil, hasTabBar: true, b: on(aloneB), c: on(aloneC)),
        Step(testDescription: "joined, B selected", shownB: joined, shownC: nil, hasTabBar: true, b: on(joined), c: off(neverShown),
             matched: ["B"], unselected: ["C"]),
        Step(testDescription: "C selected, late", shownB: nil, shownC: joined, hasTabBar: true, b: on(joined), c: off(neverShown)),
        Step(testDescription: "C selected", shownB: nil, shownC: joined, hasTabBar: true, b: off(joined), c: on(joined),
             matched: ["C"], unselected: ["B"]),
        Step(testDescription: "C moved, late", shownB: nil, shownC: moved, hasTabBar: true, b: off(joined), c: on(joined)),
        Step(testDescription: "C moved", shownB: nil, shownC: moved, hasTabBar: true, b: off(joined), c: on(moved),
             matched: ["C"], unselected: ["B"]),
        Step(testDescription: "B selected after the move, late", shownB: moved, shownC: nil, hasTabBar: true, b: off(joined), c: on(moved)),
        Step(testDescription: "B selected after the move", shownB: moved, shownC: nil, hasTabBar: true, b: on(moved), c: off(moved),
             matched: ["B"], unselected: ["C"]),
        Step(testDescription: "separated, late", shownB: aloneB, shownC: aloneC, hasTabBar: false, b: on(moved), c: off(moved)),
        Step(testDescription: "separated", shownB: aloneB, shownC: aloneC, hasTabBar: false, b: on(aloneB), c: on(aloneC),
             matched: ["B", "C"]),
    ]

    @Test(arguments: steps)
    func everyLoggedStepIsJudgedAsItWas(_ step: Step) async throws {
        let harness = Harness()
        let windows = ["B": Fixture.b, "C": WindowRef(pid: Fixture.editor, windowID: 5)]
        let frameA = Self.frame(120, 219, 388)
        var shown = [Fixture.shown(1, frameA, "A")]
        if let frame = step.shownB { shown.append(Fixture.shown(2, frame, "B")) }
        if let frame = step.shownC { shown.append(Fixture.shown(5, frame, "C")) }
        if step.hasTabBar {
            harness.accessibility.setTabs(
                [Harness.tab("B", step.shownB != nil), Harness.tab("C", step.shownC != nil)], of: shown[1])
        }
        harness.accessibility.setWindows(shown, pid: Fixture.editor)
        // The untitled ones are windows that AppKit keeps for itself.
        let own = [CGRect(x: 0, y: 669, width: 500, height: 500), CGRect(x: 0, y: 0, width: 1800, height: 39)]
        harness.server.set([
            Fixture.info(Fixture.a, frameA, "A"),
            Fixture.info(Fixture.b, step.b.frame, "B", onScreen: step.b.isOnScreen),
            Fixture.info(WindowRef(pid: Fixture.editor, windowID: 5), step.c.frame, "C", onScreen: step.c.isOnScreen),
        ] + own.enumerated().map { index, frame in
            Fixture.info(WindowRef(pid: Fixture.editor, windowID: UInt32(20 + index)), frame, "", onScreen: false)
        })

        for (name, window) in windows {
            let element = try #require(["B": 2, "C": 5][name])
            let frame = name == "B" ? step.shownB : step.shownC
            let expected: WindowMatch<AXWindow> = step.matched.contains(name)
                ? .one(Fixture.shown(Int32(element), try #require(frame), name)) : .notFound
            #expect(try harness.catalog.match(window) == expected, "\(name)")
            let isUnselected = try await within { await harness.catalog.isUnselectedTab(window) }
            #expect(isUnselected == step.unselected.contains(name), "\(name)")
        }
        let others = try await within { await harness.catalog.otherTabs(of: Fixture.b) }
        #expect(others == (step.unselected.isEmpty ? [] : Set(windows.values).subtracting([Fixture.b])))
    }
}
