import SeatCore
import Testing
@testable import OverlayUI

/// The person is back at the screen, and the overlay asks by itself whether the agents may go on.
@MainActor
struct ResumeQuestionTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private var surface: FakePromptSurface { harness.prompt.surface }

    private func leave(_ cause: StopCause) async throws {
        try await within { await overlay.stopAll(for: cause).value }
        harness.showEngine()
    }

    /// Returns when the prompt is gone, or at once when there is none.
    private func comeBack() async throws { try await within { await overlay.offerToResume().value } }

    @Test(arguments: [StopCause.macSlept, .screenLocked, .otherUser])
    func whoComesBackIsAskedOnceUntilTheAgentsWentOn(cause: StopCause) async throws {
        harness.apply(.leased(Fixture.seat(0), Fixture.window))
        try await leave(cause)
        let offer = overlay.offerToResume()
        try await surface.shown.wait()
        #expect(surface.history.last?.subject == .resume(after: cause))
        // The system tells of one return more than once.
        try await comeBack()
        harness.prompt.settle()
        harness.prompt.click(.deny)
        try await within { await offer.value }
        try await leave(.screenLocked)
        try await comeBack()
        #expect(surface.history.count == 1 && harness.control.resumed.count == 0)

        // The menu still offers it, and after that the next absence counts anew.
        try await harness.prompt.pause()
        let resume = try #require(overlay.askToResume())
        try await surface.shown.wait(for: 2)
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await resume.value }
        // Also if the overlay never saw them go on, because they were stopped again at once.
        try await leave(cause)
        try await harness.prompt.pause()
        let next = overlay.offerToResume()
        try await surface.shown.wait(for: 3)
        overlay.prompts.cancelAll()
        try await within { await next.value }
    }

    @Test func aQuestionThatAStopEndedComesUpAtTheNextReturn() async throws {
        harness.apply(.leased(Fixture.seat(0), Fixture.window))
        try await leave(.macSlept)
        let offer = overlay.offerToResume()
        try await surface.shown.wait()
        try await leave(.screenLocked)
        #expect(!surface.isVisible)
        try await within { await offer.value }
        try await harness.prompt.pause()
        let next = overlay.offerToResume()
        try await surface.shown.wait(for: 2)
        harness.prompt.settle()
        harness.prompt.click(.approve, input: harness.prompt.hardware.postedClick())
        #expect(surface.isVisible && harness.control.resumed.count == 0)
        harness.prompt.click(.approve)
        try await within { await next.value }
        #expect(harness.control.resumed.count == 1)
    }

    /// The screen can lock again before the engine has answered. A question then would lie over the lock screen.
    @Test func aStopRightAfterTheReturnKeepsTheQuestionForTheNextOne() async throws {
        harness.apply(.leased(Fixture.seat(0), Fixture.window))
        try await leave(.macSlept)
        let offer = overlay.offerToResume()
        let stop = overlay.stopAll(for: .screenLocked)
        try await within { await stop.value }
        try await within { await offer.value }
        #expect(surface.history.isEmpty)
        let next = overlay.offerToResume()
        try await surface.shown.wait()
        overlay.prompts.cancelAll()
        try await within { await next.value }
    }

    @Test func aStopRightBeforeTheQuestionOpensKeepsItClosed() async throws {
        try await leave(.macSlept)
        let resume = try #require(overlay.askToResume())
        let stop = overlay.stopAll(for: .screenLocked)
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(surface.history.isEmpty && harness.control.resumed.count == 0)
    }

    @Test(arguments: [
        // Nobody waits for the answer.
        ([.opened(Fixture.seat(0))], [.screenLocked]),
        // The person wanted it so before they left.
        ([.leased(Fixture.seat(0), Fixture.window)], [.humanStop, .screenLocked]),
        ([.leased(Fixture.seat(0), Fixture.window)], [.screenLockUnknown]), ([.leased(Fixture.seat(0), Fixture.window)], [.notResponding]),
        ([.leased(Fixture.seat(0), Fixture.window)], []),
    ] as [([CursorEvent], [StopCause])])
    func nobodyIsAskedWithoutNeed(events: [CursorEvent], stops: [StopCause]) async throws {
        for event in events { harness.apply(event) }
        for cause in stops { try await leave(cause) }
        try await comeBack()
        #expect(surface.history.isEmpty)
    }

    @Test(arguments: [
        (nil, []), (.humanStop, []), (.screenLocked, ["The screen was locked. Resume when you are ready."]),
        (.macSlept, ["The Mac went to sleep. Resume when you are ready."]),
    ] as [(StopCause?, [String])])
    func theQuestionSaysWhyTheAgentsAreStopped(cause: StopCause?, reasons: [String]) {
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        #expect(PromptContent(.resume(after: cause), names: names).reasons.map(\.text) == reasons)
    }
}
