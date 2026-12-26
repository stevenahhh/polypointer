import SystemKit

/// Why something could not be read, or why an action did not begin.
enum Problem: Error, Hashable {
    case permissionMissing, gone, notShown, otherSpace, tabNotSelected, tabBar, ambiguous, changing, stale, textsChanged, indistinct, tooLarge, humanPresent, commandGoesElsewhere, otherControl, unsupported, noAnswer, cancelled

    init(_ error: any Error, isTrusted: Bool) {
        switch error {
        case let problem as Problem: self = problem
        case is CancellationError, LaneError.notStarted(.cancelled): self = .cancelled
        case LaneError.notStarted(.processExited), LaneError.abandoned(.processExited): self = .gone
        case let failure as AXCallFailure where failure == .permissionMissing: self = .permissionMissing
        default: self = isTrusted ? .noAnswer : .permissionMissing
        }
    }

    var perceptionError: AXPerceptionError {
        switch self {
        case .permissionMissing: .permissionMissing
        case .gone: .windowGone
        case .otherSpace: .windowOnOtherSpace
        case .tabNotSelected: .tabNotSelected
        case .tabBar: .tabBar
        case .ambiguous: .ambiguousWindow
        case .stale, .textsChanged: .staleElement
        case .indistinct: .indistinctElement
        case .tooLarge: .windowTooLarge
        case .notShown, .changing, .humanPresent, .commandGoesElsewhere, .otherControl, .unsupported, .noAnswer, .cancelled: .notReadable
        }
    }
}
