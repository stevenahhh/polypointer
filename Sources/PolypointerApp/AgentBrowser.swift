/// The browser that belongs to the app, as its driver provides it.
struct AgentBrowser: Sendable {
    enum Failure: Error { case notStarted, notReachable }

    /// Starts it, or opens a window in the one that runs.
    var open: @Sendable () async throws(Failure) -> Void
    /// Asks it to quit, so that it saves its profile by itself. Nothing ever ends its process.
    var close: @Sendable () async -> Void
}
