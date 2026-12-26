import SeatCore
import Testing
@testable import AXDriver

/// The person works in a full-screen app: the app names no window of the leased one, which the catalog still finds.
@Suite struct OtherSpaceTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func addLamp() async throws -> ElementRef {
        app.add(10, "AXCheckBox", label: "Light", value: .number(0)) { $0.canPress = true }
        app.add(20, "AXStaticText", value: .text("off"))
        return try await harness.ref("Light")
    }

    @Test func aPressIsVerifiedAsInAnyOtherWindow() async throws {
        let ref = try await addLamp()
        app.change { $0.windows = [FakeApp.humanWindow] }
        app.change { $0.onPress = { _, state in
            state.change(10) { $0.value = .number(1) }
            state.change(20) { $0.value = .text("on") }
        } }
        let result = try await harness.perform(.click(.element(ref), expect: Condition(.textPresent, text: "on")))
        #expect(result.isVerified)
    }
}
