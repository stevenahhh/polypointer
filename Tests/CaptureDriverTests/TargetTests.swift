import Testing
@testable import CaptureDriver

struct TargetTests {
    @Test func onlyTheLeasedWindowIsCaptured() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.captured) == [Desk.window])
    }

    @Test func anIdentifierOwnedByAnotherProcessIsNotCaptured() async throws {
        let rig = Rig()
        rig.desk.set { $0.listed = [Desk.namesake, Desk.neighbor, nil] }
        #expect(try await rig.error() == .unavailable)
        rig.desk.set { $0.facts[Desk.window] = nil }
        #expect(try await rig.error() == .leaseLost)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func windowsOfThisAppAreNeverCaptured() async throws {
        let rig = Rig(ownPID: Desk.window.pid)
        #expect(try await rig.error() == .leaseLost)
        #expect(rig.desk.get(\.listings) == 0)
    }

    @Test func aFailedLookupIsNotAClosedWindow() async throws {
        let rig = Rig()
        rig.desk.set { $0.lookupFails = true }
        #expect(try await rig.error() == .unavailable)
    }
}
