import SeatCore
import SystemKit
import Testing
@testable import AXDriver

/// The leased window is a tab, and the person can select another one at any time.
@Suite struct TabTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func addLamp() async throws -> ElementRef {
        app.add(8, "AXGroup")
        app.add(10, "AXCheckBox", label: "Light", value: .number(0), to: 8) { $0.canPress = true }
        app.add(20, "AXStaticText", value: .text("off"), to: 8)
        return try await harness.ref("Light")
    }

    @Test func aHiddenTabIsNoClosedWindowAndIsNotOperated() async throws {
        let ref = try await addLamp()
        app.change { $0.switchTab() }
        await #expect(throws: AXPerceptionError.tabNotSelected) { try await harness.observe() }
        await #expect(throws: AXPerceptionError.tabNotSelected) { try await harness.signals(ref) }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.tabNotSelected))
        #expect(harness.validity.events == 0)
        #expect(app.pressed.isEmpty)
    }

    @Test func aSwitchRightBeforeThePressEndsIt() async throws {
        let ref = try await addLamp()
        harness.validity.during(1) { [app] in app.change { $0.switchTab() } }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.tabNotSelected))
        #expect(app.pressed.isEmpty)
    }

    /// The press does nothing. The switch makes the elements of the tab change or disappear.
    @Test(arguments: [nil, Condition.Kind.textAbsent, .textPresent]) func aSwitchAfterThePressProvesNothing(expected: Condition.Kind?) async throws {
        let ref = try await addLamp()
        app.change { $0.onPress = { _, state in
            state.switchTab()
            state.change(10) { $0.value = .number(1) }
            state.change(20) { $0.value = .text("on") }
        } }
        let expect = expected.flatMap { Condition($0, text: $0 == .textAbsent ? "off" : "on") }
        #expect(try await harness.perform(.click(.element(ref), expect: expect)).isUnverified)
        #expect(app.pressed == [10])
    }

    /// The switch comes with any question of the look after a press that does nothing.
    @Test(arguments: [FakeApp.Call.windows, .attributes, .value, .children], [false, true])
    func aSwitchWhileTheEffectIsReadProvesNothing(call: FakeApp.Call, hasCondition: Bool) async throws {
        let ref = try await addLamp()
        app.change { $0.onPress = { _, state in
            state.before[call] = { state in
                state.switchTab()
                state.change(10) { $0.value = .number(1) }
                state.change(20) { $0.value = .text("on") }
            }
        } }
        let expect = hasCondition ? Condition(.textPresent, text: "on") : nil
        #expect(try await harness.perform(.click(.element(ref), expect: expect)).isUnverified)
        #expect(app.pressed == [10])
    }

    /// The person switches a tab of another window, so the app names other windows, but not more.
    @Test func aSwitchInAnotherWindowOfTheAppProvesNothing() async throws {
        let ref = try await addLamp()
        app.change { $0.onPress = { _, state in state.windows = [FakeApp.root, 71] } }
        #expect(try await harness.perform(.click(.element(ref))).isUnverified)
    }

    // MARK: - The tab bar

    /// The window is called "B". Its bar has its own tab, one of the person and a button that closes that one.
    private func addTabGroup(selected: String, page: Bool, to parent: Int32 = FakeApp.root) {
        app.add(30, "AXTabGroup", to: parent)
        for (id, title) in [(Int32(31), selected), (32, "Of the person")] {
            app.add(id, "AXRadioButton", label: title, value: .number(id == 31 ? 1 : 0), to: 30) { tab in
                tab.canPress = true
                tab.settable = [.selected]
            }
        }
        app.addButton(33, "Close tab", to: 30)
        if page { app.add(34, "AXCheckBox", label: "Wrap", value: .number(0), to: 30) { $0.canPress = true } }
    }

    /// Also when the tab can only be selected, and when its title does not tell that it is one of the window.
    @Test(arguments: ["Of the person", "Close tab"], [("B", true), ("My name for it", true), ("B", false)])
    func nothingInTheTabBarIsOperated(name: String, bar: (title: String, canPress: Bool)) async throws {
        addTabGroup(selected: bar.title, page: false)
        if !bar.canPress { app.change { state in state.change(32) { $0.canPress = false } } }
        let ref = try await harness.ref(name)
        await #expect(throws: AXPerceptionError.tabBar) { try await harness.signals(ref) }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.tabBar))
        #expect(harness.validity.events == 0)
        #expect(app.pressed.isEmpty && app.sets.isEmpty)
    }

    /// The tab view of an app holds a page. With the title of the window it may be the bar all the same.
    @Test(arguments: [("General", true), ("B", false)]) func aTabViewWithAPageIsOneOfTheApp(selected: String, isPressed: Bool) async throws {
        addTabGroup(selected: selected, page: true)
        #expect(try await harness.perform(.click(.element(harness.ref("Wrap")))).error == (isPressed ? nil : .notDispatched(.tabBar)))
        #expect(app.pressed == (isPressed ? [34] : []))
    }

    @Test func aTabGroupDeeperInTheWindowIsOneOfTheApp() async throws {
        app.add(8, "AXGroup")
        addTabGroup(selected: "B", page: false, to: 8)
        #expect(try await harness.perform(.click(.element(harness.ref("Of the person")))).error == nil)
        #expect(app.pressed == [32])
    }

    /// The tab view of the app shows a page that has the title of the window, right before the press.
    @Test func theLastLookAsksForTheTabBarToo() async throws {
        addTabGroup(selected: "General", page: true)
        let ref = try await harness.ref("Wrap")
        harness.validity.during(1) { [app] in app.change { state in state.change(31) { $0.attributes.label = "B" } } }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.tabBar))
        #expect(app.pressed.isEmpty)
    }
}
