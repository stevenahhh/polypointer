import AppKit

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

/// What only the app knows, for the overlay to show.
@MainActor
public struct AppPart {
    /// Call `SeatOverlay.refresh` after it changed.
    let problem: @MainActor () -> AppProblem?
    /// What an agent app has to start to connect.
    let command: String
    /// The person closed the start page. Not called at the end of the app.
    let pageClosed: @MainActor () -> Void
    /// For the end of the menu, for example "Quit".
    let items: @MainActor () -> [NSMenuItem]

    public init(
        problem: @escaping @MainActor () -> AppProblem? = { nil }, command: String = "", pageClosed: @escaping @MainActor () -> Void = {},
        items: @escaping @MainActor () -> [NSMenuItem] = { [] }
    ) {
        self.problem = problem
        self.command = command
        self.pageClosed = pageClosed
        self.items = items
    }
}
