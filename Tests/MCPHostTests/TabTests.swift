import MCP
import SeatCore
import Testing
@testable import MCPHost

struct TabTests {
    @Test func aTabThatIsNotSelectedIsNeitherReadNorClickedAndIsNotGone() async throws {
        let tabs = FakeTabs(), backend = FakeBackend(), observer = FakeObserver()
        let host = try await Host(backend: backend, observer: observer, tabs: tabs)
        let client = try await host.seated(FakeCatalog.first)
        tabs.select(FakeCatalog.second)
        #expect(try await client.call("observe", ["include_image": true])["error"] == "tab_not_selected")
        #expect(try await client.call("wait_for", ["condition": ["kind": "text_present", "text": "x"]])["error"] == "tab_not_selected")
        let receipt = try await client.click()
        #expect(receipt["outcome"] == "refused")
        #expect(receipt["reason"] == "tab_not_selected")
        #expect(receipt["advice"] != nil)
        #expect(!observer.started.value)
        #expect(backend.seen.value.isEmpty)
        tabs.select(FakeCatalog.first)
        #expect(try await client.click()["outcome"] == "done")
        try await host.stop()
    }

    @Test func anotherAgentCannotLeaseAnotherTabOfTheSameWindow() async throws {
        let host = try await Host(tabs: FakeTabs())
        let first = try await host.seated(FakeCatalog.first), second = try await host.seated()
        #expect(try await second.lease(FakeCatalog.second)["error"] == "tab_held_by_another_agent")
        #expect(try await first.click()["outcome"] == "done")
        try await host.stop()
    }

    /// What was read may come from the other tab, and a failure may call the window gone.
    @Test(arguments: [nil, .windowGone] as [PerceptionError?])
    func nothingReadIsReturnedOnceTheTabWasLeft(_ failure: PerceptionError?) async throws {
        let tabs = FakeTabs(), observer = FakeObserver(failure: failure)
        observer.duringRead { tabs.select(FakeCatalog.second) }
        let host = try await Host(observer: observer, tabs: tabs)
        let client = try await host.seated(FakeCatalog.first)
        let answer = try await client.call("observe")
        #expect(answer["error"] == "tab_not_selected")
        #expect(answer["elements"] == nil)
        try await host.stop()
    }
}
