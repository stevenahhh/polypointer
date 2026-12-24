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

    /// The person switches a tab of another window, so the app names other windows, but not more.
    @Test func aSwitchInAnotherWindowOfTheAppProvesNothing() async throws {
        let ref = try await addLamp()
        app.change { $0.onPress = { _, state in state.windows = [FakeApp.root, 71] } }
        #expect(try await harness.perform(.click(.element(ref))).isUnverified)
    }
}
