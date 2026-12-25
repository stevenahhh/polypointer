import SeatCore

/// What the menu says about the last action of an agent.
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
        case .deniedBefore: .outcomeNotShown
        case .stopped: .outcomeStopped
        }
    }

    /// Nil where the outcome says it all, or the first row of the menu does.
    var reason: Message? {
        switch self {
        case .refused(let refusal): refusal.reason
        case .stopped(let cause): cause.reason
        case .deniedBefore: .reasonDeniedBefore
        case .idle, .acting, .done, .uncertain, .denied: nil
        }
    }
}

private extension Refusal {
    var reason: Message {
        switch self {
        case .humanPresent: .refusalHumanPresent
        // Also when nobody knows where the person types.
        case .wouldDivertHumanInput: .refusalHumanInput
        case .needsPointerTakeover: .refusalPointer
        case .noBackend: .refusalNoWay
        case .busy: .refusalBusy
        case .permissionMissing: .refusalPermission
        case .staleElement: .refusalChanged
        case .leaseLost: .refusalNoWindow
        case .tabNotSelected: .refusalTabNotSelected
        case .tabBar: .refusalTabBar
        case .ambiguousWindow: .refusalSameWindow
        case .indistinctElement: .refusalSameItem
        case .otherControl: .refusalOtherControl
        case .approvalVoid: .refusalApprovalVoid
        case .surroundingsUnknown: .refusalSurroundings
        case .commandGoesElsewhere: .refusalOtherWindow
        case .windowTooLarge: .refusalTooLarge
        case .noAnswer: .refusalNoAnswer
        case .textsNotCompared, .lookTooOld: .refusalNotCompared
        case .ignoresBackgroundClicks: .refusalIgnoredClick
        case .clicksDisturbedPerson: .refusalPausedApp
        }
    }
}

private extension StopCause {
    var reason: Message? {
        switch self {
        case .humanStop, .macSlept, .screenLocked, .otherUser, .screenLockUnknown, .notResponding: nil
        case .humanTookFocus: .stopHumanTookFocus
        case .humanFocusUnknown: .stopFocusUnknown
        case .windowClosed: .stopWindowClosed
        case .leaseDenied: .stopProtected
        case .seatClosed, .cancelled: .stopByAgent
        }
    }
}
