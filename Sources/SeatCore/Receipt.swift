public enum Refusal: Hashable, Sendable {
    case humanPresent, wouldDivertHumanInput, needsPointerTakeover, noBackend, busy
    case permissionMissing, staleElement, leaseLost
}

public enum StopCause: Hashable, Sendable {
    /// The human pressed "stop all", or the engine is stopped until the human resumes it.
    case humanStop
    /// The target became the human's key window while the action ran.
    case humanTookFocus
    /// The seat closed or its client disconnected.
    case seatClosed
    /// The leased window closed.
    case windowClosed
    /// The request that asked for the action was cancelled.
    case cancelled
}

/// The truthful result of one action. Only the engine creates receipts, and they never
/// carry typed text.
public struct ActionReceipt: Hashable, Sendable {
    public enum Outcome: Hashable, Sendable {
        /// Delivered, and the post-condition was verified.
        case done(Observation)
        /// The effect is unknown; the observation says what was seen.
        case uncertain(Observation)
        case refused(Refusal)
        case denied(ConfirmationReason)
        /// Interrupted. `eventsPosted` counts the events the permit authorized before the
        /// interruption; when it is not zero the action may have taken effect.
        case stopped(StopCause, eventsPosted: Int)
    }

    public let seat: SeatID
    public let intent: IntentKind
    public let outcome: Outcome
    public let backend: BackendKind?
    public let proximity: Proximity?
    public let guardReport: HumanGuard.Report?
    /// Backends whose `releaseAll` did not return in time after this action; their buttons
    /// or keys may still be held.
    public let unreleased: Set<BackendKind>

    @_spi(PermitMint) public init(
        seat: SeatID, intent: IntentKind, outcome: Outcome, backend: BackendKind?,
        proximity: Proximity?, guardReport: HumanGuard.Report?, unreleased: Set<BackendKind>
    ) {
        self.seat = seat
        self.intent = intent
        self.outcome = outcome
        self.backend = backend
        self.proximity = proximity
        self.guardReport = guardReport
        self.unreleased = unreleased
    }
}
