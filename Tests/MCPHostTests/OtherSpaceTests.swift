import MCP
import SeatCore
import Testing
@testable import MCPHost

struct OtherSpaceTests {
    @Test func listingAndLeasingLetTheAppLearnTheWindowsOnScreen() async throws {
        let host = try await Host()
        let client = try await host.seated()
        _ = try await client.call("windows_list")
        #expect(host.catalog.learns == 1)
        #expect(try await client.lease(FakeCatalog.first)["leased_window_id"] != nil)
        #expect(host.catalog.learns == 2)
        try await host.stop()
    }

    @Test func leasingAWindowOnAnotherSpaceSaysAtOnceThatThePersonHasToShowIt() async throws {
        let host = try await Host()
        host.catalog.putOnOtherSpace(FakeCatalog.second)
        let other = try await host.seated(), ordinary = try await host.seated()
        let answer = try await other.lease(FakeCatalog.second)
        #expect(answer["leased_window_id"] == 11)
        #expect(answer["advice"] != nil)
        #expect(try await ordinary.lease(FakeCatalog.first)["advice"] == nil)
        try await host.stop()
    }
}
