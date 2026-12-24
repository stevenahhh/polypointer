import ScreenCaptureKit
import Testing
@testable import CaptureDriver

struct PermissionTests {
    @Test func withoutTheGrantCaptureKitIsNotCalled() async throws {
        let rig = Rig()
        rig.desk.set { $0.isPermitted = false }
        #expect(try await rig.error() == .permissionMissing)
        #expect(rig.desk.get(\.listings) == 0 && rig.desk.get(\.captured).isEmpty)
    }

    @Test func aGrantRevokedDuringTheListingStopsTheCapture() async throws {
        let rig = Rig()
        rig.desk.during(.listing) { [desk = rig.desk] in desk.set { $0.isPermitted = false } }
        #expect(try await rig.error() == .permissionMissing)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func everyCallIntoCaptureKitIsCheckedFirst() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.unchecked) == 0 && rig.desk.get(\.permissionChecks) == 2)
    }

    @Test func aRefusalByTheSystemIsAMissingPermission() async throws {
        let declined = LiveCaptureSystem.translate(SCStreamError(.userDeclined))
        #expect(declined == .permissionMissing)
        #expect(LiveCaptureSystem.translate(SCStreamError(.internalError)) == .unavailable)
        let rig = Rig()
        rig.desk.set { $0.imageError = declined }
        #expect(try await rig.error() == .permissionMissing)
        rig.desk.set { $0.listingError = declined }
        #expect(try await rig.error() == .permissionMissing)
    }
}
