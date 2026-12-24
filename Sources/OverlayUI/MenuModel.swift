import SeatCore

/// The menu's content, independent of AppKit.
struct MenuModel: Equatable {
    enum Symbol: Equatable { case unknown, running, stopped, stuck }

    struct Row: Equatable {
        let title: String
        let detail: String
        var isWarning = false
    }

    /// A program whose requests are held back. Choosing it shows the next one.
    struct HeldRow: Equatable {
        let app: ConnectingApp
        let title: String
        let detail: String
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
    let held: [HeldRow]

    @MainActor
    init(board: SeatBoard, waiting: Set<SeatID>, heldBack: [ConnectingApp], names: SeatNames, hotKey: StopHotKey.Status) {
        let text = names.text
        stuck = (board.snapshot?.stuckInput ?? [:]).keys.sorted { ($0.pid, $0.windowID) < ($1.pid, $1.windowID) }.compactMap { window in
            guard let description = names.directory.describe(window) else { return nil }
            return Row(title: text(.stuckTitle), detail: text(.stuckDetail, names.menuPlace(description)), isWarning: true)
        }
        seats = board.seats.map { seat in
            guard let window = seat.lease else { return Row(title: names.menuSeat(seat.id), detail: text(.seatNoWindow)) }
            let place = names.menuPlace(names.directory.describe(window))
            // The engine reports an action as running while it still waits for the human.
            let activity = waiting.contains(seat.id) ? Message.activityApproval : seat.activity.message
            return Row(title: names.menuSeat(seat.id), detail: text(.seatDetail, text(activity), place))
        }
        noSeats = seats.isEmpty ? text(.menuNoSeats) : nil
        held = heldBack.map { app in
            let detail = if case .apple(let identifier) = app.signer {
                (Message.fieldIdentifier, UntrustedText.clean(identifier))
            } else {
                (Message.fieldClaimedName, UntrustedText.clean(app.claimedName))
            }
            let value = UntrustedText.fit(detail.1 ?? text(.appUnknown), width: 240)
            return HeldRow(
                app: app, title: UntrustedText.fit(names.signer(app.signer), width: 300),
                detail: text(.menuHeldDetail, text(detail.0), UntrustedText.isolated(value))
            )
        }
        let state: (Message, Symbol) = switch board.snapshot?.isStopped {
        case nil: (.statusUnknown, .unknown)
        case true?: (.statusStopped, .stopped)
        case false?: (.statusRunning, .running)
        }
        status = text(state.0)
        symbol = stuck.isEmpty ? state.1 : .stuck
        canResume = board.snapshot?.isStopped == true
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
