import Foundation

/// `sentinel`: watches for human input on behalf of a command that scripts/gui-run runs as a
/// child (scripts/e2e, CompatSuite), using this app's Input Monitoring grant. The child tags the
/// events it posts with POLY_EVENT_TAG. Runs until gui-run stops it or exits.
enum SentinelCommand {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        guard let tag = ProcessInfo.processInfo.environment["POLY_EVENT_TAG"].flatMap({ UInt64($0) }), tag != 0 else {
            Run.say("sentinel needs POLY_EVENT_TAG")
            return ExitCode.usage
        }
        guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
        // Never resumed on purpose; a checked continuation would report that as a leak.
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        return ExitCode.ok
    }
}
