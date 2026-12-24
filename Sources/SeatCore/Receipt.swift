public enum Refusal: Hashable, Sendable {
    case humanPresent, wouldDivertHumanInput, needsPointerTakeover, noBackend, busy
    case permissionMissing, staleElement, leaseLost
}

public enum StopCause: Hashable, Sendable {
    /// The human pressed "stop all".
    case humanStop
    /// The seat closed or its client disconnected.
    case seatClosed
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
        case stopped(StopCause)
    }

    public let seat: SeatID
    public let intent: IntentKind
    public let outcome: Outcome
    public let backend: BackendKind?
    public let proximity: Proximity?
    public let guardReport: HumanGuard.Report?

    @_spi(PermitMint) public init(
        seat: SeatID, intent: IntentKind, outcome: Outcome, backend: BackendKind?,
        proximity: Proximity?, guardReport: HumanGuard.Report?
    ) {
        self.seat = seat
        self.intent = intent
        self.outcome = outcome
        self.backend = backend
        self.proximity = proximity
        self.guardReport = guardReport
    }
}
