import Darwin
import Foundation

public enum Verdict: String, Hashable, Sendable {
    case go
    case noGo = "no-go"
    case untested
}

/// The experiments that decide whether a feature may be on. Accessibility and CDP features
/// without a gate do not consult the report.
public enum Gate: String, Hashable, Sendable, CaseIterable {
    case sameAppFocus = "same-app-focus"
    case sameAppFocusPrivate = "same-app-focus-private"
    case keyHold = "key-hold"
    case keyHoldPrivate = "key-hold-private"
    case browserBackground = "browser-background"
    case mouseSeize = "mouse-seize"
    /// Clicks into another application, measured only on views that accept the first click. An application cannot be
    /// asked whether a view does, so a click without a seen effect stays uncertain also when this is `go`.
    case otherAppFirstMouseClick = "other-app-first-mouse-click"
}

public struct GateResult: Hashable, Sendable {
    static let untested = GateResult(verdict: .untested, subVerdicts: [:])

    /// Decides features that need the whole gate. Optional parts can be untested or `no-go` although
    /// this is `go`, so a feature that needs a part asks `sub` too.
    public let verdict: Verdict
    public let subVerdicts: [String: Verdict]

    /// The verdict of one part; a part that is not listed is untested.
    public func sub(_ name: String) -> Verdict { subVerdicts[name] ?? .untested }
}

/// What was measured on this macOS build. Everything else is untested, and untested means off.
public struct CapabilityReport: Hashable, Sendable {
    /// Nil when the system did not name its build.
    public let osBuild: String?
    /// False after a macOS update, until the gates have been measured again.
    public let isBuildMeasured: Bool
    private let results: [Gate: GateResult]

    public subscript(gate: Gate) -> GateResult { results[gate] ?? .untested }

    public static func bundled() -> CapabilityReport {
        let url = Bundle.module.url(forResource: "capabilities", withExtension: "json")
        return CapabilityReport(json: url.flatMap { try? Data(contentsOf: $0) }, osBuild: currentOSBuild())
    }

    /// `json` is nil when the file could not be read.
    init(json: Data?, osBuild: String?) {
        self.osBuild = osBuild
        let measured = osBuild.flatMap { build in json.flatMap { CapabilitiesFile.results(in: $0, osBuild: build) } }
        isBuildMeasured = measured != nil
        results = measured ?? [:]
    }

    static func currentOSBuild() -> String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// The only place that knows the layout of capabilities.json:
/// `{ "<os build>": { "<gate>": { "verdict": "go", "subVerdicts": { "<part>": "no-go" } } } }`.
/// It is read value by value, so one damaged entry turns off its own gate and no other.
enum CapabilitiesFile {
    /// Nil when the file cannot be read or holds no usable gate for the build.
    static func results(in json: Data, osBuild: String) -> [Gate: GateResult]? {
        guard let builds = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let entries = builds[osBuild] as? [String: Any]
        else { return nil }
        var results: [Gate: GateResult] = [:]
        for gate in Gate.allCases {
            guard let entry = entries[gate.rawValue] as? [String: Any],
                  let parts = entry["subVerdicts"] as? [String: Any]
            else { continue }
            results[gate] = GateResult(verdict: verdict(entry["verdict"]), subVerdicts: parts.mapValues(verdict))
        }
        return results.isEmpty ? nil : results
    }

    private static func verdict(_ value: Any?) -> Verdict {
        (value as? String).flatMap(Verdict.init(rawValue:)) ?? .untested
    }
}
