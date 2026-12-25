public enum Refusal: Hashable, Sendable {
    case humanPresent, wouldDivertHumanInput, needsPointerTakeover, noBackend, busy
    case permissionMissing, staleElement, leaseLost
    /// The window is a tab that is not selected. Only the person can select it or move it into a window
    /// of its own, because an agent that did it would change what the person sees. The lease stays.
    case tabNotSelected
    /// The element is in the tab bar of the window, or it may be. Selecting or closing a tab changes what the
    /// person sees, so only the person does it.
    case tabBar
    /// The window cannot be told apart from another one of its app, as tabs with equal titles cannot. Observing
    /// again does not help until one of them has another title or place.
    case ambiguousWindow
    /// Nothing tells the element apart from others, and observing it again does not change that.
    case indistinctElement
    /// A press there would set off another control than the named one, or more than a person could judge:
    /// something covers the target, which can go away, or the target contains or lies in another control,
    /// which stays so. Or it is not known what a press sets off, as everywhere in web content that is read
    /// through accessibility.
    case otherControl
    /// The human approved, but right before the action the target or the texts around it were not the
    /// approved ones any more, or could not be read. The approval is used up. Observing again helps: the
    /// next attempt asks the human about what is there then.
    case approvalVoid
    /// The action needs an approval, and the texts that tell the human which item it is about could not
    /// be read, so it could not be approved and was not performed. The human may have allowed the use of
    /// the pointer before. The target was found, and observing it again does not help.
    case surroundingsUnknown
    /// The texts around the target had to be the ones of the rating, and the driver did not compare them right
    /// before the action. Observing again does not help.
    case textsNotCompared
    /// A native button without a target of its own sends its command to the key or main window of its app.
    /// That is another window than the leased one, or it is not known, and nobody can see which buttons
    /// have a target. It works again when the leased window is the main one of its app.
    case commandGoesElsewhere
    /// An earlier click on the same control showed no effect. Many views take no clicks while their app is in the
    /// background, so another one would not help.
    case ignoresBackgroundClicks
    /// Too much time passed between the last look at the target and the event. Nobody is asked again to approve it on
    /// this control while that stays the same.
    case lookTooOld
    /// At the time of an earlier event into this app, the app in front or the order of the windows changed. It gets no
    /// more until the human allows it again or Polypointer is started again.
    case clicksDisturbedPerson
    /// The app needs too long to tell all elements of the window, so nothing in it can be checked before an
    /// action. Observing again does not help.
    case windowTooLarge
    /// The app gave no usable answer in time, for example because it is busy. Another try later can succeed.
    case noAnswer
}

public enum StopCause: Hashable, Sendable {
    /// The human pressed "stop all", or the engine is stopped until the human resumes it.
    case humanStop
    /// The Mac went to sleep, the screen was locked or another user took over. As after `humanStop`,
    /// every agent stays stopped until the human resumes.
    case macSlept, screenLocked, otherUser
    /// The system did not say whether the screen is locked, so it may be. Every agent stays stopped as after
    /// `screenLocked`.
    case screenLockUnknown
    /// Polypointer did not respond, so the human could not have stopped anybody. Every agent stays stopped as after
    /// `humanStop`.
    case notResponding
    /// While the action ran, the human was in the target window or in another place where the
    /// guard plan did not fit, even if only between two events.
    case humanTookFocus
    /// While the action ran, the human may have been in the target window; it is not known.
    case humanFocusUnknown
    /// The seat closed or its client disconnected.
    case seatClosed
    /// The leased window closed.
    case windowClosed
    /// The app of the leased window may no longer be leased.
    case leaseDenied
    /// The request that asked for the action was cancelled.
    case cancelled

    /// Whether it ends the actions of all seats and not only one.
    public var isForEveryone: Bool {
        switch self {
        case .humanStop, .macSlept, .screenLocked, .otherUser, .screenLockUnknown, .notResponding: true
        case .humanTookFocus, .humanFocusUnknown, .seatClosed, .windowClosed, .leaseDenied, .cancelled: false
        }
    }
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
        /// The human was not asked, because they denied the same a short time ago.
        case deniedBefore(ConfirmationReason)
        /// Interrupted. `eventsPosted` counts the events the permit authorized before the
        /// interruption; when it is not zero the action may have taken effect.
        case stopped(StopCause, eventsPosted: Int)
    }

    public let seat: SeatID
    public let intent: IntentKind
    public let outcome: Outcome
    public let backend: BackendKind?
    /// Nil when the action ended before it was judged, or when it was refused because the human's
    /// focus was not known.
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
