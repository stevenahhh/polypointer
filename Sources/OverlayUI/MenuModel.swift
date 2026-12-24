import SeatCore

/// The menu's content, independent of AppKit.
struct MenuModel: Equatable {
    enum Symbol: Equatable { case unknown, running, noShortcut, stopped, stuck }

    struct Row: Equatable {
        let title: String
        let detail: String
    }

    /// Something the person has to put right.
    struct Warning: Equatable {
        /// The menu leads to the permissions. A window the person closes without it.
        enum Cure: Equatable { case openPermissions, closeWindow }
        let title: String
        let detail: String
        let cure: Cure
    }

    static let maxHeldRows = 4

    /// A program whose requests are held back. Choosing it shows the next one.
    struct HeldRow: Equatable {
        let app: ConnectingApp
        let title: String
        let detail: String
        /// Shown with a checkmark; it cannot be chosen again.
        let isChosen: Bool
    }

    let symbol: Symbol
    let status: String
    let canResume: Bool
    let stopShortcut: KeyCombination?
    /// Something about the stop shortcut the human must know.
    let notice: String?
    let warnings: [Warning]
    let seats: [Row]
    let held: [HeldRow]
    let hasMoreHeld: Bool

    @MainActor
    init(
        board: SeatBoard, waiting: Set<SeatID>, heldBack: [ConnectionPace.Held], names: SeatNames, hotKey: StopHotKey.Status,
        missing: [Permission] = []
    ) {
        let text = names.text
        let stuck: [Warning] = (board.snapshot?.stuckInput ?? [:]).keys.sorted { ($0.pid, $0.windowID) < ($1.pid, $1.windowID) }.compactMap { window in
            guard let description = names.directory.describe(window) else { return nil }
            return Warning(title: text(.stuckTitle), detail: text(.stuckDetail, names.menuPlace(description)), cure: .closeWindow)
        }
        warnings = stuck + missing.map { permission in
            Warning(title: text(.warningMissing, text(permission.name)), detail: text(permission.warning), cure: .openPermissions)
        }
        seats = board.seats.map { seat in
            guard let window = seat.lease else { return Row(title: names.menuSeat(seat.id), detail: text(.seatNoWindow)) }
            let place = names.menuPlace(names.directory.describe(window))
            // The engine reports an action as running while it still waits for the human.
            let activity = waiting.contains(seat.id) ? Message.activityApproval : seat.activity.message
            return Row(title: names.menuSeat(seat.id), detail: text(.seatDetail, text(activity), place))
        }
        held = heldBack.prefix(Self.maxHeldRows).map { item in
            let name = UntrustedText.fit(UntrustedText.clean(item.app.claimedName) ?? text(.appUnknown), width: 140)
            let path = UntrustedText.cleanPath(item.app.path, width: 240, font: .menuFont(ofSize: 0))
            return HeldRow(
                app: item.app, title: UntrustedText.fit(names.signer(item.app.signer), width: 300),
                detail: ([name, path].compactMap(\.self)).map(UntrustedText.isolated).joined(separator: ", "),
                isChosen: item.isChosen
            )
        }
        hasMoreHeld = heldBack.count > Self.maxHeldRows
        let state: (Message, Symbol) = switch board.isStopped {
        case nil: (.statusUnknown, .unknown)
        case true?: (Self.reason(board.stopCause), .stopped)
        case false? where hotKey == .unavailable: (.statusRunningNoShortcut, .noShortcut)
        case false?: (.statusRunning, .running)
        }
        status = text(state.0)
        symbol = stuck.isEmpty ? state.1 : .stuck
        // An engine that has not told of the stop yet could not resume either.
        canResume = board.snapshot?.isStopped == true
        switch hotKey {
        case .off:
            (stopShortcut, notice) = (nil, nil)
        case .registered(let combination, let wanted):
            stopShortcut = combination
            notice = combination == wanted ? nil : text(.hotKeyAlternate, wanted.symbols, combination.symbols)
        case .unavailable:
            (stopShortcut, notice) = (nil, text(.hotKeyUnavailable, text(.menuStopAll)))
        }
    }
}

extension MenuModel {
    /// Short after a stop by the person, who knows why.
    static func announcement(of cause: StopCause?) -> Message {
        let reason = reason(cause)
        return reason == .statusStopped ? .stopAnnounced : reason
    }

    private static func reason(_ cause: StopCause?) -> Message {
        switch cause {
        case .macSlept: .statusStoppedSleep
        case .screenLocked: .statusStoppedLocked
        case .otherUser: .statusStoppedOtherUser
        case .screenLockUnknown: .statusStoppedLockUnknown
        case .notResponding: .statusStoppedNotResponding
        default: .statusStopped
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

private extension Permission {
    /// What does not work without it.
    var warning: Message {
        switch self {
        case .accessibility: .warningAccessibility
        case .screenRecording: .warningScreenRecording
        case .inputMonitoring: .warningInputMonitoring
        }
    }
}
