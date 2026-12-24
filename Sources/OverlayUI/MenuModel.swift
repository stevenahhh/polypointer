import SeatCore

/// The menu's content, independent of AppKit.
struct MenuModel: Equatable {
    enum Symbol: Equatable { case unknown, running, stopped, stuck }

    struct Row: Equatable {
        let title: String
        let detail: String
        var isWarning = false
    }

    let symbol: Symbol
    let status: String
    let canResume: Bool
    let stopShortcut: String?
    /// Something about the stop shortcut the human must know.
    let notice: String?
    let stuck: [Row]
    let seats: [Row]
    let noSeats: String?

    @MainActor
    init(board: SeatBoard, names: SeatNames, hotKey: StopHotKey.Status) {
        let text = names.text
        // The engine does not report that a stuck window closed; the directory does.
        stuck = board.stuck.keys.sorted { ($0.pid, $0.windowID) < ($1.pid, $1.windowID) }.compactMap { window in
            guard let description = names.directory.describe(window) else { return nil }
            return Row(title: text(.stuckTitle), detail: text(.stuckDetail, names.menuPlace(description)), isWarning: true)
        }
        seats = board.seats.map { seat in
            guard let window = seat.lease else { return Row(title: names.menuSeat(seat.id), detail: text(.seatNoWindow)) }
            let place = names.menuPlace(names.directory.describe(window))
            return Row(title: names.menuSeat(seat.id), detail: text(.seatDetail, text(seat.activity.message), place))
        }
        noSeats = seats.isEmpty ? text(.menuNoSeats) : nil
        let state: (Message, Symbol) = switch board.isStopped {
        case nil: (.statusUnknown, .unknown)
        case true?: (.statusStopped, .stopped)
        case false?: (.statusRunning, .running)
        }
        status = text(state.0)
        symbol = stuck.isEmpty ? state.1 : .stuck
        canResume = board.isStopped == true
        switch hotKey {
        case .off:
            (stopShortcut, notice) = (nil, nil)
        case .registered(let combination, let wanted):
            stopShortcut = combination.symbols
            notice = combination == wanted ? nil : text(.hotKeyAlternate, wanted.symbols, combination.symbols)
        case .unavailable:
            (stopShortcut, notice) = (nil, text(.hotKeyUnavailable))
        }
    }
}

extension SeatBoard.Activity {
    var message: Message {
        switch self {
        case .idle: .activityIdle
        case .acting(.click): .activityClick
        case .acting(.hover): .activityHover
        case .acting(.typeText): .activityTypeText
        case .acting(.pressKey): .activityPressKey
        case .acting(.scroll): .activityScroll
        case .acting(.pointerDrag), .acting(.html5Drag): .activityDrag
        case .done: .outcomeDone
        case .uncertain: .outcomeUncertain
        case .refused: .outcomeRefused
        case .denied: .outcomeDenied
        case .stopped: .outcomeStopped
        }
    }
}
