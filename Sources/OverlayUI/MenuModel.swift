import SeatCore

/// Why no agent can connect or act, for reasons that only the app knows.
public struct AppProblem: Equatable, Sendable {
    public let title: String
    /// Ends with what the person can do about it.
    public let detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }
}

/// The menu's content, independent of AppKit.
struct MenuModel: Equatable {
    enum Symbol: Equatable { case unknown, running, noShortcut, waiting, stopped, problem }

    /// The first row, and what the icon says. Only words of ours, and always both lines, because a row that grew
    /// would move the ones below it under the pointer.
    struct Status: Equatable {
        let symbol: Symbol
        let title: String
        let detail: String

        init(_ symbol: Symbol, _ title: String, _ detail: String) {
            (self.symbol, self.title, self.detail) = (symbol, title, detail)
        }
    }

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

    let status: Status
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
        isAsking: Bool = false, missing: [Permission] = [], problem: AppProblem? = nil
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
        // The first that holds. One further down can hold too, but would hide what the person has to know.
        status = if !stuck.isEmpty {
            Status(.problem, text(.statusStuck), text(.statusStuckDetail))
        } else if let problem {
            Status(.problem, problem.title, problem.detail)
        } else if missing.contains(.accessibility) {
            Status(.problem, text(.statusCannotAct), text(.statusCannotActDetail))
        } else if board.isStopped == true {
            Status(.stopped, text(.statusStopped), text(Self.reason(board.stopCause)))
        } else if isAsking {
            Status(.waiting, text(.statusWaiting), text(.statusWaitingDetail))
        } else if board.isStopped == nil {
            Status(.unknown, text(.statusUnknown), text(.statusUnknownDetail))
        } else if hotKey == .unavailable {
            Status(.noShortcut, text(.statusRunning), text(.statusNoShortcut))
        } else {
            Status(.running, text(.statusRunning), Self.connected(board.seats.count, text))
        }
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
    /// Without a reason after a stop by the person, who knows it.
    static func announcement(of cause: StopCause?, _ text: Localizer) -> String {
        let reason = reason(cause)
        return text(.stopAnnounced) + (reason == .statusStoppedByPerson ? "" : " " + text(reason))
    }

    private static func reason(_ cause: StopCause?) -> Message {
        switch cause {
        case .macSlept: .statusStoppedSleep
        case .screenLocked: .statusStoppedLocked
        case .otherUser: .statusStoppedOtherUser
        case .screenLockUnknown: .statusStoppedLockUnknown
        case .notResponding: .statusStoppedNotResponding
        default: .statusStoppedByPerson
        }
    }

    private static func connected(_ count: Int, _ text: Localizer) -> String {
        switch count {
        case 0: text(.statusConnectedNone)
        case 1: text(.statusConnectedOne)
        default: text(.statusConnectedMore, String(count))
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
