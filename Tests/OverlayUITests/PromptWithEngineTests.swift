import SeatCore
import SeatEngine
import Testing
@testable import OverlayUI

private struct PromptGate: ConfirmationGate {
    let prompt: any ConfirmationPrompt
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer { await prompt.ask(request) }
}

private struct RiskyButton: RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        RiskAssessment(level: .risky, label: "Send", identity: "send-button", surroundings: .none)
    }
}

private struct WorkingBackend: InputBackend {
    let kind = BackendKind.cdp
    let performed = Counter()

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }
    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize(texts: .compared)
        performed.add()
        return Delivery(proof: .verified(Observation("clicked")), guardReport: .clean)
    }
    func releaseAll(seat: SeatID) async {}
}

/// The prompt behind the real engine.
@MainActor
struct PromptWithEngineTests {
    let prompt = PromptHarness()
    private let backend = WorkingBackend()

    private func start() async throws -> (SeatHost, Task<ActionReceipt, Never>) {
        let host = SeatHost(
            backends: [backend], humanFocus: NoFocus(), denyList: try .bundled(), clock: prompt.clock,
            classifier: RiskyButton(), gate: PromptGate(prompt: prompt.center)
        )
        let seat = try await host.engine.openSeat()
        try await host.engine.lease(LeaseCandidate(window: Fixture.window, bundleIdentifier: "com.example.editor"), for: seat)
        let action = Task { await host.engine.perform(.click(.point(WindowPoint(x: 1, y: 1))), seat: seat) }
        try await prompt.surface.shown.wait()
        prompt.settle()
        return (host, action)
    }

    @Test func aHardwareApprovalLetsTheActionRun() async throws {
        let (_, action) = try await start()
        prompt.click(.approve, input: prompt.hardware.postedClick())
        #expect(backend.performed.count == 0)
        prompt.click(.approve)
        #expect(try await within { await action.value }.outcome == .done(Observation("clicked")))
        #expect(backend.performed.count == 1)
    }

    @Test func aStopThatIsSlowerThanTheEndOfItsPromptIsNotToldAsADenial() async throws {
        let (host, action) = try await start()
        let way = Gate()
        way.close()
        prompt.center.cancelAll(for: Task {
            await way.pass()
            await host.stopAll()
        })
        for _ in 0..<100 { await Task.yield() }
        way.open()
        #expect(try await within { await action.value }.outcome == .stopped(.humanStop, eventsPosted: 0))
    }

    @Test func stopDuringAPromptEndsTheActionAndThePrompt() async throws {
        let (host, action) = try await start()
        try await within { await host.stopAll() }
        prompt.click(.approve)
        #expect(try await within { await action.value }.outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(backend.performed.count == 0)
    }
}
