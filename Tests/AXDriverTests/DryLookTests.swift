import SeatCore
import SystemKit
import Testing
@_spi(ContentCase) @testable import AXDriver

/// The dry look goes past each refusal and does nothing. Its first refusal has to be the one that `perform` answers, because the case
/// that shows a real window relies on it.
@Suite struct DryLookTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func addRow(_ id: Int32, _ name: String) {
        app.add(id, "AXRow")
        app.add(id + 1, "AXCell", to: id)
        app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1)
        app.add(id + 3, "AXCell", to: id)
        app.addButton(id + 4, "Delete", to: id + 3)
    }

    /// Looks dry at the first Delete after `change`, and then presses it.
    private func both(_ change: (FakeApp) -> Void) async throws -> (dry: [DryFinding], performed: ActionError?) {
        addRow(10, "Alice")
        addRow(20, "Carol")
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        let ref = try await within { try await driver.observe(FakeApp.leased) }.elements.first { $0.label == "Delete" }!.ref
        change(app)
        trail.begin()
        let dry = try await within { await driver.dryLook(.click(.element(ref)), in: FakeApp.leased) }
        #expect(app.pressed.isEmpty && app.sets.isEmpty, "nothing is pressed or set")
        #expect(harness.validity.events == 0, "no event is authorized")
        let performed = try await harness.attempt(.click(.element(ref)), with: driver)
        #expect(dry.first?.refusal == performed, "dry: \(dry.map { "\($0.check) \($0.refusal)" }), performed: \(String(describing: performed))")
        return (dry, performed)
    }

    @Test func anActionThatNothingRefusesListsNothing() async throws {
        let found = try await both { _ in }
        #expect(found.dry.isEmpty && found.performed == nil)
        #expect(app.pressed == [14])
    }

    /// A button directly in the window, as ProbeTarget has it: the first element of its path after the window is the button itself.
    @Test func aButtonInTheWindowThatWasReplacedIsStaleWhereverItIsNoticed() async throws {
        for id in Int32(40)...42 { app.addButton(id, nil) }
        app.addButton(10, "Light")
        let trail = EventTrail(clock: harness.clock)
        let driver = AccessibilityDriver(
            calls: app, windows: app, focus: harness.focus, lanes: harness.lanes, clock: harness.clock, trail: trail)
        let ref = try await within { try await driver.observe(FakeApp.leased) }.elements.first { $0.label == "Light" }!.ref
        app.change { $0.replace(10, with: 99) }
        let dry = try await within { await driver.dryLook(.click(.element(ref)), in: FakeApp.leased) }
        let performed = try await harness.attempt(.click(.element(ref)), with: driver)
        #expect(performed == .notDispatched(.staleElement))
        #expect(!dry.isEmpty && dry.allSatisfy { $0.refusal == .notDispatched(.staleElement) }, "\(dry.map { "\($0.check) \($0.refusal)" })")
        let signals = await #expect(throws: AXPerceptionError.self) { try await within { try await driver.signals(for: .element(ref), in: FakeApp.leased) } }
        #expect(signals as? AXPerceptionError == .staleElement)
        #expect(app.pressed.isEmpty)
    }

    @Test func aRealMissingAnswerStaysNoAnswer() async throws {
        app.addButton(10, "Light")
        let ref = try await harness.ref("Light")
        app.change { $0.failures[.attributes] = .cannotComplete }
        let found = try await harness.perform(.click(.element(ref))).error
        #expect(found != .notDispatched(.staleElement))
    }

    @Test func anElementThatWasReplacedIsListedAtThePath() async throws {
        let found = try await both { app in app.change { $0.replace(14, with: 99) } }
        #expect(found.dry.first?.check == "checkPath" && found.performed == .notDispatched(.staleElement))
    }

    @Test func aTextOfItsItemThatChangedIsListedWithItsPart() async throws {
        let found = try await both { app in app.change { $0.change(12) { $0.value = .text("Bob") } } }
        #expect(found.dry.first?.check == "checkItem" && found.dry.first?.part == .fingerprintDiffers)
    }

    @Test func anUnreadLabelInTheItemIsListedWithItsPlaceInTheTree() async throws {
        let found = try await both { app in app.change { $0.change(12) { $0.attributes.unread = [.label] } } }
        let first = try #require(found.dry.first)
        #expect(first.check == "checkItem" && first.part == .unreadLabel && found.performed == .notDispatched(.staleElement))
        #expect(first.unread.map(\.part) == ["unreadLabel"] && first.unread.map(\.path) == ["AXWindow/AXRow/AXCell/AXStaticText"])
    }

    @Test func anUnreadLabelOfAnotherItemRefusesNothing() async throws {
        let found = try await both { app in app.change { $0.change(22) { $0.attributes.unread = [.label] } } }
        #expect(found.dry.isEmpty && found.performed == nil)
    }

    @Test func aDisabledElementIsRefused() async throws {
        let found = try await both { app in app.change { $0.change(14) { $0.attributes = AXAttributes(role: "AXButton", label: "Delete", isEnabled: false) } } }
        #expect(found.performed != nil && found.dry.first?.refusal == found.performed)
    }

    @Test func aPersonInAnotherWindowOfTheAppIsListedLikeTheProductAnswers() async throws {
        let found = try await both { _ in harness.putPersonIntoTheSameApp() }
        #expect(found.performed != nil && found.dry.contains { $0.check == "askPerson" })
    }

    @Test func everyRefusalIsListedNotOnlyTheFirst() async throws {
        let found = try await both { app in
            harness.putPersonIntoTheSameApp()
            app.change { state in
                state.change(12) { $0.attributes.unread = [.label] }
                state.change(14) { $0.attributes.label = "Remove" }
            }
        }
        let checks = found.dry.map(\.check)
        #expect(checks == ["checkContent", "checkItem", "askPersonCommands"], "\(checks)")
        #expect(found.dry.first?.part == .labelDiffers && found.performed == .notDispatched(.staleElement))
    }
}
