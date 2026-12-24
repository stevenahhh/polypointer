import SeatCore

/// What the overlay knows about seats, built only from the engine's events.
struct SeatBoard: Equatable, Sendable {
    enum Activity: Equatable, Sendable {
        case idle
        case acting(IntentKind)
        case done, uncertain, refused, denied, stopped

        init(_ outcome: ActionReceipt.Outcome) {
            self = switch outcome {
            case .done: .done
            case .uncertain: .uncertain
            case .refused: .refused
            case .denied: .denied
            case .stopped: .stopped
            }
        }
    }

    struct Seat: Equatable, Sendable {
        let id: SeatID
        var lease: WindowRef?
        var activity = Activity.idle
        /// Where the last action went; nil until there is one that has a place.
        var target: Target?
    }

    private(set) var isStopped = false
    private(set) var stuck: [WindowRef: Set<BackendKind>] = [:]
    private var bySeat: [SeatID: Seat] = [:]

    var seats: [Seat] { bySeat.values.sorted { ($0.id.slot, $0.id.serial) < ($1.id.slot, $1.id.serial) } }

    subscript(id: SeatID) -> Seat? { bySeat[id] }

    /// The event stream drops its oldest events when the reader falls behind, so an event that
    /// proves a seat exists also adds it. A receipt does not: it can follow the seat's closing.
    mutating func apply(_ event: CursorEvent) {
        switch event {
        case .opened(let id):
            adopt(id)
        case .closed(let id):
            bySeat[id] = nil
        case .leased(let id, let window):
            if window != nil { adopt(id) }
            guard bySeat[id] != nil else { return }
            bySeat[id] = Seat(id: id, lease: window)
        case .acting(let id, let window, let kind, let target, _):
            adopt(id)
            bySeat[id]?.lease = window
            bySeat[id]?.activity = .acting(kind)
            if let target { bySeat[id]?.target = target }
        case .finished(let receipt):
            bySeat[receipt.seat]?.activity = Activity(receipt.outcome)
        case .stopped:
            isStopped = true
        case .resumed:
            isStopped = false
        case .inputStuck(let window, let unreleased):
            stuck[window, default: []].formUnion(unreleased)
        }
    }

    /// A slot holds one seat, so a newer seat in it means the older one closed.
    private mutating func adopt(_ id: SeatID) {
        guard bySeat[id] == nil else { return }
        bySeat = bySeat.filter { $0.key.slot != id.slot }
        bySeat[id] = Seat(id: id)
    }
}
