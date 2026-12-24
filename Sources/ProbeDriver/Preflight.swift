import Foundation

enum Preflight {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        let missing = Grant.missing
        Run.write([
            "type": "preflight",
            "identity": Identity.report,
            "grants": Dictionary(uniqueKeysWithValues: Grant.allCases.map { ($0.rawValue, $0.isGranted) }),
            "missing": missing.map(\.rawValue),
        ], to: STDOUT_FILENO)
        if missing.isEmpty { return ExitCode.ok }
        Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", "))")
        return ExitCode.missingGrant
    }
}
