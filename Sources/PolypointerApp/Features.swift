import SystemKit

/// Which gated features are on, and why the others are off.
struct Features: Equatable, Sendable {
    enum Off: Equatable, Sendable {
        case forcedOff
        /// Nothing was measured on this build of macOS.
        case buildNotMeasured
        case notMeasured
        case failed
        /// The measurement passed, but this version of the app has no code for it.
        case notIncluded
    }

    /// Set to anything, even to nothing, it turns every private feature off. There is no value that
    /// turns one on.
    static let publicOnlySwitch = "POLY_PUBLIC_ONLY"

    private let off: [Gate: Off]

    init(report: CapabilityReport, environment: [String: String], included: Set<Gate>) {
        let isPublicOnly = environment[Self.publicOnlySwitch] != nil
        var off: [Gate: Off] = [:]
        for gate in Gate.allCases {
            if isPublicOnly, gate.isPrivate {
                off[gate] = .forcedOff
            } else if !report.isBuildMeasured {
                off[gate] = .buildNotMeasured
            } else {
                switch report[gate].verdict {
                case .untested: off[gate] = .notMeasured
                case .noGo: off[gate] = .failed
                case .go: off[gate] = included.contains(gate) ? nil : .notIncluded
                }
            }
        }
        self.off = off
    }

    func isOn(_ gate: Gate) -> Bool { off[gate] == nil }
    func whyOff(_ gate: Gate) -> Off? { off[gate] }

    /// Only what the features that are on need.
    var neededPermissions: [Permission] {
        [.accessibility, .screenRecording] + (isOn(.mouseSeize) ? [.inputMonitoring] : [])
    }
}

extension Gate {
    /// Uses interfaces that Apple does not document.
    var isPrivate: Bool {
        switch self {
        case .sameAppFocusPrivate, .keyHoldPrivate: true
        case .sameAppFocus, .keyHold, .browserBackground, .mouseSeize, .otherAppFirstMouseClick: false
        }
    }
}
