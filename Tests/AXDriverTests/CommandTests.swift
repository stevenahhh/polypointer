import SeatCore
import Testing
@testable import AXDriver
@testable import SystemKit

/// A native button without a target of its own sends its command to the key or main window of its app.
@Suite struct CommandTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private static let refused = ActionError.notDispatched(.commandGoesElsewhere)

    private func add(_ role: String, subrole: String? = nil, in place: String = "AXGroup") {
        app.add(9, place)
        app.add(10, role, label: "Delete", to: 9) { element in
            element.attributes.subrole = subrole
            element.canPress = true
        }
    }

    private func press(_ harness: Harness? = nil) async throws -> ActionError? {
        let harness = harness ?? self.harness
        return try await harness.perform(.click(.element(harness.ref("Delete")))).error
    }

    @Test(arguments: [
        ("AXButton", nil, "AXGroup"), ("AXButton", "AXToggle", "AXGroup"), ("AXMenuItem", nil, "AXMenu"), ("AXLink", nil, "AXGroup"),
        ("AXImage", nil, "AXGroup"), ("AXStaticText", nil, "AXGroup"), ("AXIncrementor", nil, "AXGroup"), ("AXCell", nil, "AXGroup"),
        ("AXSomethingNew", nil, "AXGroup"),
        ("AXCheckBox", nil, "AXGroup"), ("AXCheckBox", "AXSwitch", "AXGroup"), ("AXCheckBox", "AXToggle", "AXGroup"),
        ("AXRadioButton", nil, "AXRadioGroup"), ("AXSlider", nil, "AXToolbar"), ("AXDisclosureTriangle", nil, "AXToolbar"),
    ] as [(String, String?, String)])
    func whatMaySendACommandIsNotPressedWhileThePersonIsInAnotherWindowOfTheApp(role: String, subrole: String?, place: String) async throws {
        add(role, subrole: subrole, in: place)
        harness.putPersonIntoTheSameApp()
        #expect(try await press() == Self.refused)
        #expect(harness.validity.events == 0)
        #expect(app.pressed.isEmpty)
    }

    @Test(arguments: [
        ("AXDisclosureTriangle", nil, "AXGroup"), ("AXSlider", nil, "AXGroup"), ("AXButton", nil, "AXWebArea"), ("AXLink", nil, "AXWebArea"),
        ("AXCheckBox", nil, "AXWebArea"), ("AXRadioButton", nil, "AXWebArea"),
    ] as [(String, String?, String)])
    func whatActsOnItselfAndWebContentArePressedThere(role: String, subrole: String?, place: String) async throws {
        add(role, subrole: subrole, in: place)
        harness.putPersonIntoTheSameApp()
        #expect(try await press() == nil)
        #expect(app.pressed == [10])
    }

    /// The person is in another app, and this one names its key and its main window.
    @Test(arguments: [
        (FakeApp.root, FakeApp.root, true), (nil, FakeApp.root, true), (40, FakeApp.root, true),
        (FakeApp.humanWindow, FakeApp.root, false), (FakeApp.root, FakeApp.humanWindow, false), (FakeApp.root, nil, false), (nil, nil, false),
    ] as [(Int32?, Int32?, Bool)])
    func inAnAppInTheBackgroundItsMainWindowDecides(key: Int32?, main: Int32?, isPressed: Bool) async throws {
        add("AXButton")
        app.add(40, "AXSheet")
        app.change { ($0.focused, $0.main) = (key, main) }
        #expect(try await press() == (isPressed ? nil : Self.refused))
        #expect(app.pressed == (isPressed ? [10] : []))
    }

    @Test(arguments: [FakeApp.Call.mainWindow, .focusedWindow], [AXCallFailure(.failure), .cannotComplete])
    func aWindowThatCannotBeReadIsNotTheLeasedOne(call: FakeApp.Call, failure: AXCallFailure) async throws {
        add("AXButton")
        app.change { $0.failures[call] = failure }
        #expect(try await press() == Self.refused)
        #expect(harness.validity.events == 0)
        #expect(app.pressed.isEmpty)
    }

    @Test func aWindowThatIsNoLongerTheMainOneInTheLastLookGetsNoPress() async throws {
        add("AXButton")
        harness.validity.during(1) { [app] in app.change { $0.main = FakeApp.humanWindow } }
        #expect(try await press() == Self.refused)
        #expect(app.pressed.isEmpty)
    }

    // MARK: - Making the window the main one, which is off

    private func harness(makesWindowMain: Bool) -> Harness { Harness(app: app, calls: app, windows: app, makesWindowMain: makesWindowMain) }

    @Test(arguments: [true, false]) func anAppInTheBackgroundGetsAnotherMainWindowOnlyWhenThatIsOn(isOn: Bool) async throws {
        add("AXButton")
        app.change { ($0.focused, $0.main) = (FakeApp.humanWindow, FakeApp.humanWindow) }
        app.change { $0.onSet = { id, _, _, state in (state.focused, state.main) = (id, id) } }
        #expect(try await press(harness(makesWindowMain: isOn)) == (isOn ? nil : Self.refused))
        #expect(app.change { $0.setAttributes } == (isOn ? [.main] : []))
        #expect(app.pressed == (isOn ? [10] : []))
    }

    /// The app does not do it, or the person comes to the app right before.
    @Test(arguments: [true, false]) func withoutTheMainWindowOrWithThePersonInTheAppNothingIsPressed(isPersonThere: Bool) async throws {
        add("AXButton")
        app.change { ($0.focused, $0.main) = (FakeApp.humanWindow, FakeApp.humanWindow) }
        app.change { $0.onSet = { _, _, _, _ in } }
        let harness = harness(makesWindowMain: true)
        if isPersonThere { harness.validity.during(1) { [app] in app.change { $0.personEnters(FakeApp.humanWindow) } } }
        #expect(try await press(harness) == Self.refused)
        #expect(app.change { $0.setAttributes } == (isPersonThere ? [] : [.main]))
        #expect(app.pressed.isEmpty)
    }

    @Test func theAppOfThePersonNeverGetsAnotherMainWindow() async throws {
        add("AXButton")
        let harness = harness(makesWindowMain: true)
        harness.putPersonIntoTheSameApp()
        #expect(try await press(harness) == Self.refused)
        #expect(harness.validity.events == 0)
        #expect(app.sets.isEmpty)
    }
}
