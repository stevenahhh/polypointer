import AppKit
@_spi(PermitMint) import SeatCore
import Testing
@testable import OverlayUI

/// An agent that asks at once for what the person just denied is denied without a prompt.
@MainActor
struct RecentDenialTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private var prompt: PromptHarness { harness.prompt }

    private nonisolated static func request(_ label: String = "Delete", slot: Int = 0, _ around: String = "Alice") -> ConfirmationRequest {
        Fixture.request(label: label, slot: slot, surroundings: Surroundings([around]))
    }

    /// Asks and answers as the person does. Nil lets the time run out.
    private func ask(_ request: ConfirmationRequest, _ choice: PromptChoice?) async throws -> ConfirmationAnswer {
        try await prompt.pause()
        let before = prompt.surface.shown.count, question = Task { await overlay.prompts.ask(request) }
        try await prompt.surface.shown.wait(for: before + 1)
        prompt.settle()
        if let choice { prompt.click(choice) } else { prompt.clock.advance(by: .seconds(61)) }
        return try await within { await question.value }
    }

    /// Without anybody at the screen, so it hangs if a prompt appears.
    private func askAlone(_ request: ConfirmationRequest) async throws -> ConfirmationAnswer {
        let before = prompt.surface.history.count
        defer { #expect(prompt.surface.history.count == before) }
        return try await within { await overlay.prompts.ask(request) }
    }

    @Test func whatThePersonDeniedIsNotShownAgainForFiveMinutes() async throws {
        #expect(try await ask(Self.request(), .deny) == .denied)
        for _ in 0..<2 { #expect(try await askAlone(Self.request()) == .deniedBefore) }
        prompt.clock.advance(by: .seconds(299))
        #expect(try await askAlone(Self.request()) == .deniedBefore)
        // A repeated question does not make it longer.
        prompt.clock.advance(by: .seconds(1))
        #expect(try await ask(Self.request(), .approve) == .approved)
    }

    /// Another button, another agent, another item, or an action of another kind.
    @Test(arguments: [
        request("Send"), request(slot: 1), request("Delete", "Bob"), Fixture.request(label: "Delete", intent: .pressKey, surroundings: Surroundings(["Alice"])),
    ])
    func anythingElseIsShown(other: ConfirmationRequest) async throws {
        #expect(try await ask(Self.request(), .deny) == .denied)
        #expect(try await ask(other, .approve) == .approved)
    }

    @Test func onlyAnAnswerOfThePersonCounts() async throws {
        #expect(try await ask(Self.request(), nil) == .denied)
        try await prompt.pause()
        let question = Task { await overlay.prompts.ask(Self.request()) }
        try await prompt.surface.shown.wait(for: 2)
        overlay.stopAll()
        #expect(try await within { await question.value } == .denied)
        #expect(try await ask(Self.request(), .approve) == .approved)
    }

    /// Who denied by mistake would otherwise wait for a prompt that does not come.
    @Test func thePersonCanLetTheQuestionsOfAnAgentBeShownAgain() async throws {
        let title = "Show Denied Requests Again"
        for slot in 0..<2 { harness.apply(.leased(Fixture.seat(slot), Fixture.window)) }
        for slot in 0..<2 { #expect(try await ask(Self.request(slot: slot), .deny) == .denied) }
        #expect(!harness.titles.contains(title))
        #expect(try await askAlone(Self.request()) == .deniedBefore)
        harness.apply(.finished(Fixture.receipt(Fixture.seat(0), .deniedBefore(.risk(.risky)))))
        #expect(harness.details.first == "Asked again, not shown: you did not allow it before")
        let place = try #require(harness.titles.firstIndex(of: title))
        #expect(harness.titles[place - 1] == "Agent 1" && harness.titles[place + 1] == "Agent 2")
        harness.press(place)
        #expect(!harness.titles.contains(title))
        #expect(try await ask(Self.request(), .approve) == .approved)
        // It was the choice for one agent.
        #expect(try await askAlone(Self.request(slot: 1)) == .deniedBefore)
    }
}
