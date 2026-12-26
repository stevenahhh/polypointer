import Testing
@testable import OverlayUI

@MainActor
struct PermissionTests {
    let access = FakePermissionAccess()

    /// The button says so, whether the system was asked before or not.
    @Test func everyRequestOpensSettingsUntilItIsGranted() {
        let center = PermissionCenter(access: access)
        center.request(.accessibility)
        center.request(.accessibility)
        access.granted = [.screenRecording]
        center.request(.screenRecording)
        #expect(access.requests == [.accessibility])
        #expect(access.settings == [.accessibility, .accessibility])
        #expect(center.rows.map(\.isGranted) == [false, true])
    }
}
