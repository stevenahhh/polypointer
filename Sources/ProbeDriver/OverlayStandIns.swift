import AppKit
import OverlayUI
import SeatCore
import SeatEngine
import Synchronization

/// Does nothing to any window. It can fail an action and hold back the release that follows.
final class ScriptedBackend: InputBackend {
    let kind = BackendKind.cdp
    private struct State {
        var clicks = 0
        var holdsRelease = false
        var held: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    /// Clicks that were really carried out, so each was approved.
    var clicks: Int { state.withLock { $0.clicks } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        // The windows of the stage are scripted, so no text around a target changes.
        try permit.authorize(texts: .compared)
        if intent.kind == .scroll { throw .dispatchedUnverified(Observation("scripted failure")) }
        if intent.kind == .click { state.withLock { $0.clicks += 1 } }
        return Delivery(proof: .verified(Observation("scripted")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        await withCheckedContinuation { continuation in
            let isHeld = state.withLock { state in
                if state.holdsRelease { state.held.append(continuation) }
                return state.holdsRelease
            }
            if !isHeld { continuation.resume() }
        }
    }

    func holdReleases() { state.withLock { $0.holdsRelease = true } }

    func letReleasesReturn() {
        let held = state.withLock { state in
            defer { (state.holdsRelease, state.held) = (false, []) }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }
}

/// Only clicks ask the human.
struct ScriptedRisk: RiskClassifier {
    /// The engine asks nobody about a target whose surroundings are unknown.
    var surroundings = Surroundings.none

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        guard case .click(.point(let point), _) = intent else { return RiskAssessment(level: .safe) }
        return RiskAssessment(level: .risky, label: "Test \(point.x)", identity: "test-button", surroundings: surroundings)
    }
}

struct UnknownFocus: HumanFocusSource {
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { HumanFocusLog(.noKeyWindow(frontApp: nil)).trail(since: mark) }
}

/// The engine needs the gate before the overlay exists.
final class PromptGate: ConfirmationGate {
    let prompt = Mutex<(any ConfirmationPrompt)?>(nil)
    private let count = Mutex(0)

    /// How often the engine wanted to ask the human.
    var asked: Int { count.withLock { $0 } }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        count.withLock { $0 += 1 }
        return await prompt.withLock { $0 }?.ask(request) ?? .denied
    }
}

/// Says where the windows of the seats are. The harness decides, so cursors can be put anywhere.
@MainActor
final class ScriptedDirectory: SeatDirectory {
    var frames: [SeatCore.WindowRef: CGRect] = [:]
    func name(of seat: SeatID) -> String? { nil }
    func describe(_ window: SeatCore.WindowRef) -> WindowDescription? {
        frames[window].map { WindowDescription(appName: "ProbeTarget", title: "Test", frame: $0) }
    }
    func location(of element: ElementRef, in window: SeatCore.WindowRef) -> WindowPoint? { nil }
    func windowsInView() -> WindowStack { .unknown }
}
