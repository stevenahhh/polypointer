import SeatCore

/// What the overlay knows about the engine: events say what happened, `reconcile` says what is.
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

    /// The engine's own answer; nil until it has given one. Events never change it.
    private(set) var isStopped: Bool?
    /// The newest stop an event reported.
    private(set) var stopEpoch: UInt64 = 0
    private(set) var stuck: [WindowRef: Set<BackendKind>] = [:]
    private var bySeat: [SeatID: Seat] = [:]
    /// Per slot, a seat named only by a receipt: it closed, or its earlier events were lost.
    private var doubtful: [Int: SeatID] = [:]

    var seats: [Seat] { bySeat.values.sorted { ($0.id.slot, $0.id.serial) < ($1.id.slot, $1.id.serial) } }

    /// Every seat whose lease the engine should be asked for.
    var mentioned: [SeatID] { Array(bySeat.keys) + doubtful.values }

    subscript(id: SeatID) -> Seat? { bySeat[id] }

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
            if bySeat[receipt.seat] == nil { doubtful[receipt.seat.slot] = receipt.seat }
            bySeat[receipt.seat]?.activity = Activity(receipt.outcome)
        case .stopped(let epoch):
            stopEpoch = max(stopEpoch, epoch)
        case .resumed:
            break
        case .inputStuck(let window, let unreleased):
            stuck[window, default: []].formUnion(unreleased)
        }
    }

    /// Takes the engine's answers, given after every event applied so far. Only an open seat has a
    /// lease, and a window with stuck input is never leased.
    mutating func reconcile(isStopped: Bool, leases: [SeatID: WindowRef]) {
        self.isStopped = isStopped
        for id in doubtful.values where leases[id] != nil { adopt(id) }
        for (id, seat) in bySeat where seat.lease != leases[id] { bySeat[id] = Seat(id: id, lease: leases[id]) }
        for window in leases.values { stuck[window] = nil }
    }

    /// A slot holds one seat, so a newer seat in it means the older one closed.
    private mutating func adopt(_ id: SeatID) {
        doubtful[id.slot] = nil
        guard bySeat[id] == nil else { return }
        bySeat = bySeat.filter { $0.key.slot != id.slot }
        bySeat[id] = Seat(id: id)
    }
}
