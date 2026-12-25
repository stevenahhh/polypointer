import SeatCore
import Synchronization
@testable import SeatEngine

typealias Script = @Sendable (Intent, borrowing ActionPermit) async throws(ActionError) -> Delivery

final class FakeBackend: InputBackend {
    let kind: BackendKind
    let released = Signal()
    private let disturbances: Set<Disturbance>
    private let script: Script
    private let calls = Mutex<(performs: Int, releases: [SeatID])>((0, []))

    init(_ kind: BackendKind, disturbances: Set<Disturbance> = [], script: @escaping Script = FakeBackend.verified) {
        self.kind = kind
        self.disturbances = disturbances
        self.script = script
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer(disturbances: disturbances) }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        calls.withLock { $0.performs += 1 }
        return try await script(intent, permit)
    }

    func releaseAll(seat: SeatID) async {
        calls.withLock { $0.releases.append(seat) }
        released.fire()
    }

    var performCount: Int { calls.withLock { $0.performs } }
    var releases: [SeatID] { calls.withLock { $0.releases } }

    static let verified: Script = { _, permit throws(ActionError) in
        try permit.authorize(texts: .compared)
        return Delivery(proof: .verified(Observation("element state changed")), guardReport: .clean)
    }

    /// Posts one event, then fails with `error`.
    static func failingAfterDispatch(_ error: ActionError) -> Script {
        { _, permit throws(ActionError) in
            try permit.authorize(texts: .compared)
            throw error
        }
    }

    static func failing(_ error: ActionError) -> Script {
        { _, _ throws(ActionError) in throw error }
    }
}

/// A backend whose gesture pauses until the test resumes it. In `.midGesture` it posts "down",
/// pauses, then posts "up"; in `.afterLastEvent` it posts both and pauses before returning.
final class GestureBackend: InputBackend {
    enum Pause { case midGesture, afterLastEvent }

    let kind: BackendKind
    let started = Signal()
    let resume = Signal()
    let finished = Signal()
    let releaseEntered = Signal()
    private let pause: Pause
    private let releaseGate: Signal?
    private let sameAppDisturbances: Set<Disturbance>
    private let log = Mutex<(events: [String], lateError: ActionError?, releases: [SeatID], inFlight: Bool)>(([], nil, [], false))
    private let releaseEntries = Mutex(0)

    /// `releaseGate`, when given, holds every `releaseAll` until it fires. `sameAppDisturbances`
    /// is what the offer reports when the human is in another window of the target's app.
    init(
        _ kind: BackendKind = .cdp, pause: Pause = .midGesture, releaseGate: Signal? = nil,
        sameAppDisturbances: Set<Disturbance> = []
    ) {
        self.kind = kind
        self.pause = pause
        self.releaseGate = releaseGate
        self.sameAppDisturbances = sameAppDisturbances
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        Offer(disturbances: context.proximity == .sameApp ? sameAppDisturbances : [])
    }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        log.withLock { $0.inFlight = true }
        defer {
            log.withLock { $0.inFlight = false }
            finished.fire()
        }
        try permit.authorize(texts: .compared)
        log.withLock { $0.events.append("down") }
        if pause == .afterLastEvent {
            try permit.authorize(texts: .compared)
            log.withLock { $0.events.append("up") }
        }
        started.fire()
        await resume.wait()
        if pause == .midGesture {
            do throws(ActionError) {
                try permit.authorize(texts: .compared)
                log.withLock { $0.events.append("up") }
            } catch {
                log.withLock { $0.lateError = error }
                throw error
            }
        }
        return Delivery(proof: .verified(Observation("drop observed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        releaseEntries.withLock { $0 += 1 }
        releaseEntered.fire()
        await releaseGate?.wait()
        log.withLock { $0.releases.append(seat) }
    }

    var events: [String] { log.withLock { $0.events } }
    var lateError: ActionError? { log.withLock { $0.lateError } }
    var releases: [SeatID] { log.withLock { $0.releases } }
    /// Calls to `releaseAll`, including one that has not returned.
    var releaseCalls: Int { releaseEntries.withLock { $0 } }
}

final class FakeFocus: HumanFocusSource {
    private let log: Mutex<HumanFocusLog>

    init(_ focus: HumanFocus) { log = Mutex(HumanFocusLog(focus)) }

    convenience init(_ window: WindowRef) { self.init(.window(window)) }

    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { log.withLock { $0.trail(since: mark) } }

    func set(_ focus: HumanFocus) { log.withLock { $0.record(focus) } }

    func set(_ window: WindowRef) { set(.window(window)) }
}

struct FixedRisk: RiskClassifier {
    let level: RiskLevel

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        RiskAssessment(level: level, identity: "fixed-target", surroundings: .none)
    }
}

/// Returns the scripted assessments in order, one per call (the last repeats), and runs
/// `onCall` first.
final class ScriptedClassifier: RiskClassifier {
    private let steps: Mutex<[RiskAssessment]>
    private let count = Mutex(0)
    private let onCall: @Sendable () -> Void

    init(_ steps: [RiskAssessment], onCall: @escaping @Sendable () -> Void = {}) {
        self.steps = Mutex(steps)
        self.onCall = onCall
    }

    /// Each label is its own target identity.
    convenience init(level: RiskLevel, labels: [String], onCall: @escaping @Sendable () -> Void = {}) {
        self.init(labels.map { RiskAssessment(level: level, label: $0, identity: $0, surroundings: .none) }, onCall: onCall)
    }

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        onCall()
        count.withLock { $0 += 1 }
        return steps.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
    }

    var calls: Int { count.withLock { $0 } }
}

/// Gives every request the same answer, records what was asked, and runs `onDecide` first.
final class RecordingGate: ConfirmationGate {
    private let asked = Mutex<[ConfirmationReason]>([])
    private let answer: ConfirmationAnswer
    private let onDecide: @Sendable () -> Void

    init(_ answer: ConfirmationAnswer = .approved, onDecide: @escaping @Sendable () -> Void = {}) {
        self.answer = answer
        self.onDecide = onDecide
    }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        onDecide()
        asked.withLock { $0.append(request.reason) }
        return answer
    }

    var reasons: [ConfirmationReason] { asked.withLock { $0 } }
}

/// Never answers; `entered` fires when it is asked.
final class SilentGate: ConfirmationGate {
    let entered = Signal()
    private let never = Signal()

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        entered.fire()
        await never.wait()
        return .approved
    }
}

struct TakeoverPolicy: GuardPolicy {
    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        offer.disturbances == [.systemCursor] ? .takeOverPointer : (offer.disturbances.isEmpty ? .verifyOnly : nil)
    }
}

/// Allows a focus borrow in the human's app and records the proximity it was asked about.
final class RecordingPolicy: GuardPolicy {
    private let seen = Mutex<[Proximity]>([])

    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        seen.withLock { $0.append(context.proximity) }
        return context.proximity == .sameApp ? .borrowFocus(context.window, budget: .milliseconds(100)) : .verifyOnly
    }

    var proximities: [Proximity] { seen.withLock { $0 } }
}
