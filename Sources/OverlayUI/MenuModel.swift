import SeatCore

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

    /// An agent, in the color of its cursor.
    struct Row: Equatable {
        let slot: Int
        let title: String
        let detail: String
        /// Its window, where the detail is about something else.
        var place: String?
        /// Set while questions of it are not shown because the person denied the same before.
        var hushed: SeatID?
    }

    struct AnsweredRow: Equatable {
        let answered: AnsweredApp
        let lines: AppLines
    }

    /// Something that keeps agents from acting, and what the person can do about it.
    struct Warning: Equatable {
        /// The menu leads to the permissions, and to the question about a paused app. The person quits and reopens an app
        /// without it.
        enum Cure: Equatable { case openPermissions, reopenApp, allowClicks(PausedApp) }
        let title: String
        let detail: String
        let cure: Cure
    }

    /// Something about the stop shortcut the person must know, where the first row does not say it.
    struct Notice: Equatable {
        let title: String
        var detail: String?
    }

    static let maxHeldRows = 4

    /// An app that asked to connect: who signed it, then what it says about itself.
    struct AppLines: Equatable {
        let title: String
        let detail: String

        @MainActor
        init(_ app: ConnectingApp, names: SeatNames) {
            let name = UntrustedText.fit(UntrustedText.clean(app.claimedName) ?? names.text(.appUnknown), width: 140)
            let path = UntrustedText.cleanPath(app.path, width: 240, font: .menuFont(ofSize: 0))
            title = UntrustedText.fit(names.signer(app.signer), width: 300)
            detail = [name, path].compactMap(\.self).map(UntrustedText.isolated).joined(separator: ", ")
        }
    }

    /// An app whose requests are held back. Choosing it shows the next one.
    struct HeldRow: Equatable {
        let app: ConnectingApp
        let lines: AppLines
        /// Shown with a checkmark; it cannot be chosen again.
        let isChosen: Bool
    }

    let status: Status
    let canResume: Bool
    let stopShortcut: KeyCombination?
    let notice: Notice?
    let warnings: [Warning]
    let seats: [Row]
    let held: [HeldRow]
    let hasMoreHeld: Bool
    let answered: [AnsweredRow]

    @MainActor
    init(
        board: SeatBoard, waiting: Set<SeatID>, heldBack: [ConnectionPace.Held], names: SeatNames, hotKey: StopHotKey.Status,
        isAsking: Bool = false, unanswered: Set<SeatID> = [], missing: [Permission] = [], problem: AppProblem? = nil,
        answered: [AnsweredApp] = [], paused: [PausedApp] = [], repeating: Set<SeatID> = []
    ) {
        let text = names.text
        let stuck: [Warning] = (board.snapshot?.stuckInput ?? [:]).keys.sorted { ($0.pid, $0.windowID) < ($1.pid, $1.windowID) }.compactMap { window in
            guard let description = names.directory.describe(window) else { return nil }
            return Warning(title: text(.stuckTitle), detail: text(.stuckDetail, names.menuPlace(description)), cure: .reopenApp)
        }
        warnings = stuck + missing.map { permission in
            Warning(title: text(.warningMissing, text(permission.name)), detail: text(permission.warning), cure: .openPermissions)
        } + paused.map { app in
            let name = UntrustedText.fit(UntrustedText.clean(app.label) ?? text(.appUnknown), width: 140)
            return Warning(title: text(.pausedTitle), detail: text(.pausedDetail, UntrustedText.isolated(name), text(app.reason)), cure: .allowClicks(app))
        }
        seats = board.seats.map { seat in
            let slot = seat.id.slot, title = names.menuSeat(seat.id), hushed = repeating.contains(seat.id) ? seat.id : nil
            guard let window = seat.lease else { return Row(slot: slot, title: title, detail: text(.seatNoWindow), hushed: hushed) }
            let place = names.menuPlace(names.directory.describe(window))
            // The engine reports an action as running while it still waits for the human.
            let activity: Message = switch seat.activity {
            case _ where waiting.contains(seat.id): .activityApproval
            case .denied where unanswered.contains(seat.id): .outcomeUnanswered
            default: seat.activity.message
            }
            guard let reason = seat.activity.reason else {
                return Row(slot: slot, title: title, detail: text(.seatDetail, text(activity), place), hushed: hushed)
            }
            return Row(slot: slot, title: title, detail: text(.seatDetail, text(activity), text(reason)), place: place, hushed: hushed)
        }
        held = heldBack.prefix(Self.maxHeldRows).map { HeldRow(app: $0.app, lines: AppLines($0.app, names: names), isChosen: $0.isChosen) }
        self.answered = answered.map { AnsweredRow(answered: $0, lines: AppLines($0.app, names: names)) }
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
            notice = combination == wanted ? nil : Notice(title: text(.hotKeyAlternate, wanted.symbols, combination.symbols))
        case .unavailable:
            stopShortcut = nil
            notice = status.symbol == .noShortcut ? nil : Notice(title: text(.hotKeyUnavailable), detail: text(.hotKeyUnavailableDetail))
        }
    }
}

extension MenuModel {
    /// Without a reason after a stop by the person, who knows it.
    static func announcement(of cause: StopCause?, _ text: Localizer) -> String {
        let reason = reason(cause)
        return text(.stopAnnounced) + (reason == .statusStoppedByPerson ? "" : " " + text(reason))
    }

    static func reason(_ cause: StopCause?) -> Message {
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
