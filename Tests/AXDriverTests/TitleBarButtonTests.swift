import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver
@testable import SystemKit

/// A close, minimize, zoom or full screen button that is a direct child of the window is read again by its own content, and what lies below
/// it is not: the system adds and removes parts of it by itself. Round 3 of runs 20 text and same-app ended at an AXGroup below such a button.
@Suite struct TitleBarButtonTests {
    static let subroles = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    enum Change: String, CaseIterable, Sendable {
        case comes, goes, changes
    }

    /// A change, and whether it comes before the first look or between the first and the last one.
    struct Moment: Sendable, CustomStringConvertible {
        let change: Change, isLate: Bool

        var description: String { "\(change) \(isLate ? "late" : "early")" }

        static let all = Change.allCases.flatMap { change in [false, true].map { Moment(change: change, isLate: $0) } }
    }

    let harness = Harness()
    var app: FakeApp { harness.app }

    /// The window of ProbeTarget: a text view, a field, buttons, a slider, a text, and the button of the title bar with a group in it.
    /// `deep` puts that button in a group of the window, where it is no button of the title bar.
    private func window(subrole: String, role: String = "AXButton", deep: Bool = false, hasChild: Bool = true) {
        app.add(101, "AXScrollArea")
        app.add(102, "AXTextArea", value: .text("Notes"), to: 101)
        app.add(103, "AXScrollBar", to: 101)
        app.add(130, "AXTextField", value: .text("Body")) { $0.settable = [.value, .selectedText]; $0.selection = NSRange(location: 4, length: 0) }
        app.addButton(110, "Press")
        app.add(115, "AXStaticText", value: .text("Draft saved"))
        app.addButton(112, "Command")
        app.add(113, "AXSlider")
        app.add(114, "AXValueIndicator", to: 113)
        // Three buttons without a name beside each other look alike, which is what makes the evidence of the field hold all of them.
        for (id, other) in [(121, "AXCloseButton"), (122, "AXFullScreenButton")] as [(Int32, String)] {
            app.add(id, "AXButton") { $0.attributes.subrole = other; $0.canPress = true }
        }
        if deep { app.add(140, "AXGroup") }
        app.add(120, role, to: deep ? 140 : FakeApp.root) { $0.attributes.subrole = subrole; $0.canPress = true }
        if hasChild { app.add(123, "AXGroup", to: 120) }
    }

    private func apply(_ change: Change) {
        switch change {
        case .comes: app.add(124, "AXGroup", to: 120)
        case .goes: app.change { $0.change(120) { $0.children.removeAll { $0 == 123 } } }
        case .changes: app.change { $0.change(123) { $0.attributes.label = "Other" } }
        }
    }

    /// The change comes before the first look, or between the first and the last one.
    private func type(
        after change: @escaping @Sendable () -> Void, isLate: Bool
    ) async throws -> (error: ActionError?, last: EventTrail.Step?) {
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        _ = try await within { try await driver.observe(FakeApp.leased) }
        let target = try #require(driver.references.reference(to: FakeApp.element(130), in: FakeApp.leased))
        if isLate { harness.validity.during(1, change) } else { change() }
        trail.begin()
        let error = try await harness.attempt(.typeText("x", into: .element(target)), with: driver)
        return (error, trail.steps.last)
    }

    @Test func theWindowTypesWhenNothingChanges() async throws {
        window(subrole: "AXMinimizeButton")
        let found = try await type(after: {}, isLate: true)
        #expect(found.error == nil && app.sets == [130], "\(String(describing: found))")
    }

    @Test(arguments: subroles, Moment.all)
    func aPartThatComesGoesOrChangesBelowAWindowButtonDoesNotEndTyping(subrole: String, moment: Moment) async throws {
        window(subrole: subrole, hasChild: moment.change != .comes)
        let found = try await type(after: { [self] in apply(moment.change) }, isLate: moment.isLate).error
        #expect(found == nil && app.sets == [130], "\(subrole) \(moment)")
    }

    @Test(arguments: subroles, Change.allCases)
    func theSameSubroleDeeperInTheWindowStillEndsIt(subrole: String, change: Change) async throws {
        window(subrole: subrole, deep: true, hasChild: change != .comes)
        let found = try await type(after: { [self] in apply(change) }, isLate: true).error
        #expect(found != nil && app.sets.isEmpty, "\(subrole) \(change)")
    }

    @Test(arguments: subroles)
    func aGroupWithThatSubroleIsNoWindowButton(subrole: String) async throws {
        window(subrole: subrole, role: "AXGroup")
        let found = try await type(after: { [self] in apply(.comes) }, isLate: true).error
        #expect(found != nil && app.sets.isEmpty, "\(subrole)")
    }

    @Test func aChangedTextBesideTheWindowButtonStillEndsIt() async throws {
        window(subrole: "AXCloseButton")
        let found = try await type(after: { [app] in app.change { $0.change(115) { $0.value = .text("Sending") } } }, isLate: true).error
        #expect(found != nil && app.sets.isEmpty)
    }

    @Test func aChangedNameOfTheWindowButtonItselfStillEndsIt() async throws {
        window(subrole: "AXCloseButton")
        let found = try await type(after: { [app] in app.change { $0.change(120) { $0.attributes.label = "Quit" } } }, isLate: true).error
        #expect(found != nil && app.sets.isEmpty)
    }

    @Test(arguments: Change.allCases)
    func whenTheWindowButtonIsTheTargetWhatLiesBelowItStillEndsIt(change: Change) async throws {
        window(subrole: "AXMinimizeButton", hasChild: change != .comes)
        _ = try await harness.observe()
        let target = try #require(harness.driver.references.reference(to: FakeApp.element(120), in: FakeApp.leased))
        harness.validity.during(1) { [self] in apply(change) }
        let found = try await harness.perform(.click(.element(target))).error
        #expect(found != nil && app.pressed.isEmpty, "\(change)")
    }

    @Test func theEvidenceOfAFieldHoldsTheWindowButtonByItsOwnContent() throws {
        window(subrole: "AXMinimizeButton")
        let outline = TreeOutline(try harness.driver.readTree(FakeApp.element(FakeApp.root)))
        func index(_ id: Int32) throws -> Int { try #require(outline.nodes.firstIndex { $0.element == FakeApp.element(id) }) }
        let readings = outline.evidence(of: try index(130), withTold: false)
        let button = readings.first { $0.element == FakeApp.element(120) }
        #expect(button != nil && button?.children == nil)
        #expect(!readings.contains { $0.element == FakeApp.element(123) })
        let own = outline.evidence(of: try index(120), withTold: false)
        #expect(own.contains { $0.element == FakeApp.element(123) })
    }
}
