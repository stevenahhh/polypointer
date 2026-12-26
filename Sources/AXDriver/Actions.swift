import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// This backend holds nothing between two calls: no button, no key, no gesture and no open menu. A
/// release therefore only drops the step that has not acted yet and waits for the one that has.
///
/// The report covers the key window and the front app as the app itself names them right after the
/// action. It says nothing about the order of windows, which is not looked at.
extension AccessibilityDriver: InputBackend {
    public var kind: BackendKind { .accessibility }

    /// Judges by the arguments alone: no lock and no call. What the app has to say is asked in
    /// `perform`, before anything is authorized.
    public func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        guard context.proximity != .sameWindow, let request = Request(intent) else { return nil }
        let opensMenu = request.isClick && MenuReference.opensMenu(request.reference)
        return Offer(disturbances: opensMenu ? [.keyWindow] : [])
    }

    public func releaseAll(seat: SeatID) async { await steps.dropAndWait(for: seat) }

    public func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        // Another plan expects a guard around the action, and this backend runs none.
        guard permit.guardPlan == .verifyOnly, let request = Request(intent) else { throw .notDispatched(.unsupported) }
        guard let target = references.find(request.reference, in: permit.window) else { throw .notDispatched(.staleElement) }
        var disturbances: Set<Disturbance> = []
        var proven: String?
        for operation in request.operations {
            let acted: Acted?
            do {
                acted = try await act(operation, on: target, expect: request.expect, permit: permit)
            } catch {
                throw await actionError(error, in: permit.window, afterEarlierStep: proven != nil)
            }
            guard let acted else { continue }
            let proof = await verify(acted, expect: request.expect, window: permit.window, until: permit.deadline)
            guard let changed = acted.disturbances else { throw .dispatchedUnverified(proof.observation) }
            disturbances.formUnion(changed)
            guard case .verified(let seen) = proof else { return Delivery(proof: proof, guardReport: Self.report(disturbances)) }
            proven = seen.summary
        }
        // Without a step, everything is scrolled as far as it goes already.
        let proof = proven.map { Proof.verified(Observation($0)) } ?? .unverified(Observation("nothing to do: already at the end"))
        return Delivery(proof: proof, guardReport: Self.report(disturbances))
    }

    private static func report(_ disturbances: Set<Disturbance>) -> HumanGuard.Report {
        disturbances.isEmpty ? .clean : .violated(disturbances)
    }

    /// An element that is gone is stale for an action wherever it is noticed, because observing again helps. Whoever only reads, observe and
    /// wait_for, looks again or says that the window is gone, and never tells of an element that nobody named. Without trust every failure
    /// is the missing permission.
    static func problem(ofAction error: any Error, isTrusted: Bool) -> Problem {
        if let failure = error as? AXCallFailure, failure == .invalidElement, isTrusted { return .stale }
        return Problem(error, isTrusted: isTrusted)
    }

    func actionError(_ error: any Error, in window: WindowRef, afterEarlierStep: Bool) async -> ActionError {
        let found: ActionError
        if let error = error as? ActionError {
            found = error
        } else {
            found = switch await explain(Self.problem(ofAction: error, isTrusted: calls.isTrusted), window) {
            case .permissionMissing: .notDispatched(.permissionMissing)
            case .gone, .notShown, .otherSpace, .changing, .stale: .notDispatched(.staleElement)
            case .tabNotSelected: .notDispatched(.tabNotSelected)
            case .tabBar: .notDispatched(.tabBar)
            case .ambiguous: .notDispatched(.ambiguousWindow)
            case .textsChanged: .notDispatched(.surroundingsChanged)
            case .tooLarge: .notDispatched(.windowTooLarge)
            case .humanPresent: .notDispatched(.humanPresent)
            case .commandGoesElsewhere: .notDispatched(.commandGoesElsewhere)
            case .otherControl: .notDispatched(.otherControl)
            // For an element that nothing tells apart too: `staleElement` would ask to observe again.
            case .unsupported, .indistinct: .notDispatched(.unsupported)
            case .noAnswer: .notDispatched(.noAnswer)
            case .cancelled: .stopped
            }
        }
        guard afterEarlierStep, case .notDispatched = found else { return found }
        return .dispatchedUnverified(Observation("only the first part was done"))
    }

    /// Looks, asks the permit, looks again and acts, all in one turn. This is the only way to act, for
    /// every operation. Nil when there is nothing to do.
    private func act(
        _ operation: Operation, on target: Referenced, expect: Condition?, permit: borrowing ActionPermit
    ) async throws -> Acted? {
        let window = permit.window
        let seat = permit.seat
        let stop = permit.stopCheck
        let mustBeUnchanged = permit.textsMustBeUnchanged
        return try await whileChanging(until: permit.deadline) { deadline in
            try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                let changes = Changes()
                let first = try await turn.call(until: deadline) { [self] in
                    // An app that reports no changes is still operated; its effect is looked for at the end.
                    try? changes.subscribe { try calls.observeChanges(pid: window.pid, $0) }
                    return try look(operation, on: target, in: window, expect: expect, mustBeUnchanged: mustBeUnchanged)
                }
                guard let first else { return nil }
                // Registered before the authorization, so a release that starts right after it waits.
                let step = steps.start(for: seat)
                let unused = Unused()
                do {
                    try permit.authorize(texts: first.texts)
                    return try await turn.call(until: deadline) { [self] in
                        defer { steps.finish(step, for: seat) }
                        do {
                            return try carryOut(
                                operation, on: target, in: window, expect: expect, mustBeUnchanged: mustBeUnchanged, after: first,
                                as: step, unless: stop, changes: changes)
                        } catch {
                            // `carryOut` throws only before it calls the app: what the app answers to the call is part of its result.
                            // Not after it made the window main, which the person may notice.
                            if !first.needsMain { unused.mark() }
                            throw error
                        }
                    }
                } catch LaneError.abandoned(let reason) {
                    // The call finishes the step when it returns.
                    if step.drop() {
                        permit.returnUnusedEvent()
                        throw LaneError.notStarted(reason)
                    }
                    throw ActionError.dispatchedUnverified(Observation("the app did not return from the action"))
                } catch {
                    steps.finish(step, for: seat)
                    // The event was authorized, but the app was never called: the receipt says that nothing was done.
                    if unused.isMarked { permit.returnUnusedEvent() }
                    throw error
                }
            }
        }
    }
}

/// Whether the last look ended the step before the app was called.
private final class Unused: Sendable {
    private let marked = Mutex(false)

    func mark() { marked.withLock { $0 = true } }

    var isMarked: Bool { marked.withLock { $0 } }
}

/// An intent this backend can carry out, taken apart.
struct Request {
    let reference: ElementRef
    let operations: [Operation]
    var expect: Condition?
    var isClick = false

    init?(_ intent: Intent) {
        switch intent {
        case .click(.element(let reference), let expect):
            (self.reference, operations, self.expect, isClick) = (reference, [.click], expect, true)
        case .typeText(let text, into: .element(let reference)):
            (self.reference, operations) = (reference, [.insert(text)])
        case .scroll(.element(let reference), let dx, let dy) where dx != 0 || dy != 0:
            self.reference = reference
            operations = [(AXLink.verticalScrollBar, dy), (.horizontalScrollBar, dx)].filter { $0.1 != 0 }.map(Operation.scroll)
        default:
            return nil
        }
    }
}

/// Each operation is authorized on its own.
enum Operation: Sendable {
    case click
    case insert(String)
    case scroll(AXLink, points: Double)
    /// Only looked at here; another driver posts the event.
    case clickByEvent, scrollByEvent

    var isByEvent: Bool {
        switch self {
        case .clickByEvent, .scrollByEvent: true
        case .click, .insert, .scroll: false
        }
    }
}

private extension Proof {
    var observation: Observation {
        switch self {
        case .verified(let seen), .unverified(let seen): seen
        }
    }
}
