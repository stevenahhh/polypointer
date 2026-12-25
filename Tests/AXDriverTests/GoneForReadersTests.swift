import SeatCore
import Testing
@testable import AXDriver

/// An element that is gone is stale for an action. Whoever only reads, observe and wait_for, do what they did: look again, or say that the
/// window is gone, and never tell of an element that nobody named.
@Suite struct GoneForReadersTests {
    private func waitFor(_ call: FakeApp.Call, isClosed: Bool) async throws -> String {
        let harness = Harness(), app = harness.app
        app.add(20, "AXStaticText", value: .text("on"))
        app.change { state in
            state.failures[call] = .invalidElement
            if isClosed { state.before[call] = { state in (state.match, state.isListed) = (.notFound, false) } }
        }
        // The fake clock lets a sleep of less than five seconds pass at once, so nothing waits on time here.
        return try await within { [harness] in
            do throws(AXPerceptionError) {
                _ = try await harness.driver.waitFor(Condition(.textPresent, text: "on")!, in: FakeApp.leased)
                return "holds"
            } catch { return "\(error)" }
        }
    }

    @Test(arguments: [FakeApp.Call.attributes, .children])
    func waitingLooksAgainWhenTheWindowIsGoneForOneQuestion(call: FakeApp.Call) async throws {
        #expect(try await waitFor(call, isClosed: false) == "holds")
    }

    @Test(arguments: [FakeApp.Call.attributes, .children])
    func waitingSaysThatTheWindowIsGoneWhenItClosed(call: FakeApp.Call) async throws {
        #expect(try await waitFor(call, isClosed: true) == "windowGone")
    }

    @Test func observingSaysThatItCannotBeReadNowWhenTheWindowIsGoneForOneQuestion() async throws {
        let harness = Harness()
        harness.app.change { $0.failures[.attributes] = .invalidElement }
        await #expect(throws: AXPerceptionError.notReadable) { try await harness.observe() }
    }
}
