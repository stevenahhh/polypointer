import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

struct ReadingTests {
    @Test func aConditionIsWaitedForInThePage() async throws {
        let harness = try await Harness()
        let asked = Mutex(0)
        harness.browser.onRead { [browser = harness.browser] name, _ in
            guard name == "untilHolds" else { return nil }
            // The first page navigates while it waits.
            guard asked.withLock({ $0 += 1; return $0 }) == 1 else { return nil }
            browser.changePage { $0.loader = "LOADER-2" }
            return .error(-32000, "Inspected target navigated or closed")
        }
        let condition = Condition(.textPresent, text: "비밀 문구")!
        let seen = try await within { try await harness.driver.waitFor(condition, in: Fixture.window) }
        #expect(!seen.summary.contains("비밀"))
        #expect(asked.withLock { $0 } == 2)
    }

    @Test func aWaitInAnElementEndsWithTheElement() async throws {
        let harness = try await Harness()
        let ref = try #require(try await harness.observe().elements.first?.ref)
        let condition = Condition(.textAbsent, text: "x", within: ref)!
        for reaction in [FakeBrowser.Reaction.result("gone"), .error(-32000, "Inspected target navigated or closed")] {
            harness.browser.onRead { name, _ in name == "untilHolds" ? reaction : nil }
            await #expect(throws: PageReadError.staleElement) {
                try await within { try await harness.driver.waitFor(condition, in: Fixture.window) }
            }
        }
    }

    @Test func aCancelledWaitLeavesNothingInThePage() async throws {
        let harness = try await Harness()
        let asked = Signal(), cancelled = Signal()
        harness.browser.onRead { name, _ in
            if name == "untilHolds" { asked.fire() }
            if name == "cancel" { cancelled.fire() }
            return name == "untilHolds" ? .silence : nil
        }
        let wait = Task { try await harness.driver.waitFor(Condition(.textPresent, text: "x")!, in: Fixture.window) }
        try await within { await asked.wait() }
        wait.cancel()
        try await within { await cancelled.wait() }
        await #expect(throws: PageReadError.notReadable) { try await within { try await wait.value } }
    }

    @Test func valuesOfSecureFieldsAreDroppedEvenIfThePageReaderSentOne() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in
            guard name == "observe" else { return nil }
            return .result(["truncated": false, "elements": [[
                "token": "t", "role": "textfield", "label": "Password", "value": "hunter2", "secure": true,
                "x": 0, "y": 0, "width": 9, "height": 9,
            ]]])
        }
        let field = try #require(try await harness.observe().elements.first)
        #expect(field.isSecure && field.value == nil)
    }

    @Test func problemsHaveTheirOwnErrors() async throws {
        let harness = try await Harness()
        harness.browser.setPages([FakeBrowser.Page(), FakeBrowser.Page(target: "PAGE-2")])
        await #expect(throws: PageReadError.ambiguousWindow) { try await harness.observe() }
        harness.browser.setPages([FakeBrowser.Page(url: "chrome://settings/")])
        await #expect(throws: PageReadError.notReadable) { try await harness.observe() }
        harness.windows.set([])
        await #expect(throws: PageReadError.windowGone) { try await harness.observe() }
        harness.windows.set(nil)
        await #expect(throws: PageReadError.notReadable) { try await harness.observe() }
    }

    @Test func clickHandlersAreFoundOrUnknown() async throws {
        let harness = try await Harness()
        func signals() async throws -> ElementSignals {
            let ref = try #require(try await harness.observe().elements.first?.ref)
            let found = try await within { [driver = harness.driver] in await driver.signals(for: .element(ref), in: Fixture.window) }
            return try #require(found)
        }
        #expect(try await signals().clickHandlers == .none)
        #expect(try await signals().roleOrigin == .native)
        let click: JSONValue = ["listeners": [["type": "click"]]]
        let cases: [(JSONValue, FakeBrowser.Reaction, ElementSignals.ClickHandlers)] = [
            ("node-0", .result(click), .onElement), ("node-0", .result(["listeners": [["type": "focus"]]]), .onElement),
            ("node-0", .result(["listeners": [["type": "keydown"]]]), .none), ("node-1", .result(click), .onAncestor), ("window", .result(click), .onAncestor),
            ("node-1", .result([:]), .unknown),
            ("node-0", .error(-32601, "'DOMDebugger.getEventListeners' wasn't found"), .unknown),
        ]
        for (node, reaction, expected) in cases {
            harness.browser.on { $0.method == "DOMDebugger.getEventListeners" && $0.params["objectId"] == node ? reaction : nil }
            #expect(try await signals().clickHandlers == expected, "\(node)")
        }
        harness.browser.onRead { name, _ in name == "signals" ? .result(["token": "t", "role": "textfield"]) : nil }
        let unread = try await signals()
        #expect(unread.roleOrigin == .unknown && unread.visibleText == nil)
        harness.browser.onRead { name, _ in name == "signals" ? .result(["token": "t", "role": "button", "text": ""]) : nil }
        #expect(try await signals().visibleText == "")
    }

    @Test func aNewReaderLearnsWhichFieldsWerePasswords() async throws {
        let harness = try await Harness()
        harness.browser.onRead { name, _ in name == "untold" ? .result(1) : nil }
        _ = try await harness.observe()
        harness.driver.forget(Fixture.window)
        harness.browser.onRead { _, _ in nil }
        _ = try await harness.observe()
        let remembered = harness.browser.commands.filter { $0.params["arguments"]?.array?.first?["value"] == "remember" }
        #expect(remembered.map { $0.params["arguments"]?.array?.last?["objectId"] } == ["secret-7"])
        #expect(harness.browser.commands.last { $0.method == "DOM.resolveNode" }?.params["backendNodeId"] == 7)
        // Another document has other fields.
        harness.driver.forget(Fixture.window)
        harness.browser.changePage { $0.loader = "LOADER-2" }
        _ = try await harness.observe()
        #expect(harness.browser.commands.filter { $0.method == "DOM.resolveNode" }.count == 1)
    }
}
