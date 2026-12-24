import Testing
@testable import OverlayUI

@MainActor
struct PermissionTests {
    let access = FakePermissionAccess()

    @Test func onlyTheSecondMouseNeedsInputMonitoringAndOnlyThePageAsksForIt() {
        let center = PermissionCenter(access: access)
        #expect(center.rows.map(\.permission) == [.accessibility, .screenRecording])
        center.request(.inputMonitoring)
        center.setSecondMouseEnabled(true)
        #expect(access.requests.isEmpty && access.settings.isEmpty)
        #expect(center.rows.map(\.permission).contains(.inputMonitoring))
        center.request(.inputMonitoring)
        #expect(access.requests == [.inputMonitoring])
        center.setSecondMouseEnabled(false)
        #expect(!center.rows.map(\.permission).contains(.inputMonitoring))
    }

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
