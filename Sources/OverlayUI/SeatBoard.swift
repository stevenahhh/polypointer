import SeatCore

/// What the last actions of the open seats left behind. The engine's snapshot has no results and
/// no targets, so these come from the event stream, and after a gap in it nothing older is kept.
struct SeatTraces: Equatable, Sendable {
    struct Trace: Equatable, Sendable {
        let seat: SeatID
        /// The window the trace belongs to; nil when only a receipt was seen.
        var window: WindowRef?
        var outcome: SeatBoard.Activity?
        var target: Target?
    }

    private var bySlot: [Int: Trace] = [:]
    private var position: UInt64?

    subscript(seat: SeatID) -> Trace? { bySlot[seat.slot].flatMap { $0.seat == seat ? $0 : nil } }

    mutating func apply(_ update: CursorUpdate) {
        if let position, update.position != position + 1 { bySlot = [:] }
        position = update.position
        switch update.event {
        case .leased(let seat, let window):
            keep(Trace(seat: seat, window: window))
        case .acting(let seat, let window, _, let target, _):
            var trace = self[seat] ?? Trace(seat: seat)
            if trace.window != window { trace = Trace(seat: seat, window: window) }
            if let target { trace.target = target }
            keep(trace)
        case .finished(let receipt):
            var trace = self[receipt.seat] ?? Trace(seat: receipt.seat)
            trace.outcome = SeatBoard.Activity(receipt.outcome)
            keep(trace)
        case .opened, .closed, .stopped, .resumed, .inputStuck, .vacated:
            break
        }
    }

    /// A receipt can follow the closing of its seat, when the slot may have a newer one.
    private mutating func keep(_ trace: Trace) {
        if let other = bySlot[trace.seat.slot], other.seat.serial > trace.seat.serial { return }
        bySlot[trace.seat.slot] = trace
    }
}

/// What the overlay shows: the state is the engine's snapshot, and a stop that is in force before a snapshot shows it.
struct SeatBoard: Equatable, Sendable {
    enum Activity: Equatable, Sendable {
        case idle
        case acting(IntentKind)
        case done, uncertain, denied, deniedBefore
        case refused(Refusal)
        case stopped(StopCause)

        init(_ outcome: ActionReceipt.Outcome) {
            self = switch outcome {
            case .done: .done
            case .uncertain: .uncertain
            case .refused(let refusal): .refused(refusal)
            case .denied: .denied
            case .deniedBefore: .deniedBefore
            case .stopped(let cause, _): .stopped(cause)
            }
        }
    }

    struct Seat: Equatable, Sendable {
        let id: SeatID
        var lease: WindowRef?
        var activity = Activity.idle
        /// Where the last action in this window went; nil until there is one that has a place.
        var target: Target?
    }

    /// Nil until the engine has given one.
    let snapshot: EngineSnapshot?
    /// By slot.
    let seats: [Seat]
    /// Why agents were stopped after the snapshot was made.
    var unseenStop: StopCause?

    /// Nil while nothing is known.
    var isStopped: Bool? { unseenStop == nil ? snapshot?.isStopped : true }
    /// The snapshot has the first cause since the last resume, so it comes first.
    var stopCause: StopCause? { snapshot?.isStopped == true ? snapshot?.stopCause : unseenStop }

    init(snapshot: EngineSnapshot? = nil, traces: SeatTraces = SeatTraces()) {
        self.snapshot = snapshot
        seats = (snapshot?.seats ?? []).map { seat in
            let trace = traces[seat.id]
            return Seat(
                id: seat.id, lease: seat.lease,
                activity: seat.runningAction.map(Activity.acting) ?? trace?.outcome ?? .idle,
                target: trace?.window == seat.lease ? trace?.target : nil
            )
        }
    }

    subscript(id: SeatID) -> Seat? { seats.first { $0.id == id } }
}
