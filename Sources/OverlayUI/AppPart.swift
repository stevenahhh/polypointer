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

/// An app that asked to connect, and what the person answered.
public struct AnsweredApp: Hashable, Sendable {
    public let app: ConnectingApp
    public let isAllowed: Bool

    public init(app: ConnectingApp, isAllowed: Bool) {
        self.app = app
        self.isAllowed = isAllowed
    }
}

/// An app in which agents may not click for now, because something changed for the person while one acted there.
public struct PausedApp: Hashable, Sendable {
    public enum Change: Hashable, Sendable, CaseIterable {
        case appCameForward, otherAppCameForward
        /// A window of the app, in front of one of another app.
        case windowCameForward
        /// Nobody could read which app was in front.
        case notKnown
    }

    public let identifier: String
    /// What the app calls itself.
    public let name: String?
    public let change: Change
    /// It cannot be told whether the person made the change or an agent.
    public let mayBePerson: Bool

    public init(identifier: String, name: String?, change: Change, mayBePerson: Bool) {
        self.identifier = identifier
        self.name = name
        self.change = change
        self.mayBePerson = mayBePerson
    }

    /// Without the person it names only the time and blames no agent, because an app can come forward by itself.
    var reason: Message {
        switch change {
        case .appCameForward: mayBePerson ? .pausedAppByEither : .pausedApp
        case .otherAppCameForward: mayBePerson ? .pausedOtherAppByEither : .pausedOtherApp
        case .windowCameForward: mayBePerson ? .pausedWindowByEither : .pausedWindow
        case .notKnown: .pausedNotKnown
        }
    }

    /// Both come from the app. The identifier stands in for a name that nobody can read.
    var label: String { name.flatMap { UntrustedText.clean($0) == nil ? nil : $0 } ?? identifier }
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
    /// The person took an answer back. An app that was allowed may not connect any more, and one that was not may ask
    /// again. Nothing here allows anything.
    let takeBack: @MainActor (AnsweredApp) -> Void
    /// Asked whenever the menu is drawn, so nobody has to tell of a change.
    let pausedApps: @MainActor () -> [PausedApp]
    /// The person let agents click there again, with a click that `HardwareInputPolicy` accepts.
    let allowAgain: @MainActor (PausedApp) -> Void
    /// For the end of the menu, for example "Quit".
    let items: @MainActor () -> [NSMenuItem]

    public init(
        problem: @escaping @MainActor () -> AppProblem? = { nil }, command: String = "", pageClosed: @escaping @MainActor () -> Void = {},
        takeBack: @escaping @MainActor (AnsweredApp) -> Void = { _ in }, pausedApps: @escaping @MainActor () -> [PausedApp] = { [] },
        allowAgain: @escaping @MainActor (PausedApp) -> Void = { _ in }, items: @escaping @MainActor () -> [NSMenuItem] = { [] }
    ) {
        self.problem = problem
        self.command = command
        self.pageClosed = pageClosed
        self.takeBack = takeBack
        self.pausedApps = pausedApps
        self.allowAgain = allowAgain
        self.items = items
    }
}
