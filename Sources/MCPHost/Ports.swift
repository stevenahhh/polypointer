import Foundation
import SeatCore

/// One window as the window catalog describes it. Titles are untrusted data: they go to the agent
/// as JSON values and never influence the server.
public struct WindowDescription: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?
    public let appName: String?
    public let title: String?

    public init(window: WindowRef, bundleIdentifier: String?, appName: String?, title: String?) {
        self.window = window
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.title = title
    }
}

public enum PerceptionError: Error, Hashable, Sendable {
    case permissionMissing
    /// The window closed before or while it was read.
    case windowGone
    /// The window cannot be told apart from another one.
    case ambiguousWindow
    /// The observer cannot evaluate the condition of `wait_for`.
    case unsupportedCondition
}

/// The list of windows on screen. The app adapts the window catalog to it.
public protocol WindowListing: Sendable {
    func windows() async throws(PerceptionError) -> [WindowDescription]
}

public struct WindowFrame: Hashable, Sendable {
    public let origin: WindowPoint
    public let width: Double
    public let height: Double

    public init(origin: WindowPoint, width: Double, height: Double) {
        self.origin = origin
        self.width = width
        self.height = height
    }
}

/// An element of a leased window. Never put the value of a secure text field in it.
public struct ObservedElement: Hashable, Sendable {
    public let ref: ElementRef
    public let role: String
    public let label: String?
    public let value: String?
    public let frame: WindowFrame?

    public init(ref: ElementRef, role: String, label: String?, value: String?, frame: WindowFrame?) {
        self.ref = ref
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
    }
}

public struct ObservedImage: Hashable, Sendable {
    public let data: Data
    public let mimeType: String
    /// Image pixels per window point.
    public let scale: Double

    public init(data: Data, mimeType: String, scale: Double) {
        self.data = data
        self.mimeType = mimeType
        self.scale = scale
    }
}

public struct WindowObservation: Hashable, Sendable {
    public let elements: [ObservedElement]
    public let image: ObservedImage?

    public init(elements: [ObservedElement], image: ObservedImage?) {
        self.elements = elements
        self.image = image
    }
}

/// Reads a leased window. The server calls it only for the window the seat holds, bounds every
/// call and cancels its task at the limit.
public protocol WindowObserving: Sendable {
    func observe(_ window: WindowRef, includeImage: Bool) async throws(PerceptionError) -> WindowObservation
    /// Returns what was seen once `condition` holds. Driven by observers, never by polling; it
    /// ends its observation when its task is cancelled.
    func waitFor(_ condition: Expectation, in window: WindowRef) async throws(PerceptionError) -> Observation
}

/// The program that started the relay, read from the relay's parent process and its code
/// signature, never from anything the client reports.
public struct LaunchingApp: Hashable, Sendable {
    public let name: String
    public let path: String
    public let signingIdentifier: String
    /// The designated requirement of its signature; two processes with the same one are one app.
    public let designatedRequirement: String

    public init(name: String, path: String, signingIdentifier: String, designatedRequirement: String) {
        self.name = name
        self.path = path
        self.signingIdentifier = signingIdentifier
        self.designatedRequirement = designatedRequirement
    }
}

public struct LaunchRequest: Hashable, Sendable {
    /// Something the prompt must tell the human, for the prompt to localize.
    public enum Caution: String, Hashable, Sendable {
        case anyProgramOfThisUserCanStartTheRelay =
            "Any program running as this user can start the relay, so this names the program that started it, not who controls that program."
    }

    public let app: LaunchingApp
    public let caution = Caution.anyProgramOfThisUserCanStartTheRelay

    public init(app: LaunchingApp) { self.app = app }
}

/// Asks the human whether a launching app may connect agents. An implementation accepts only
/// hardware input and closes the prompt when its task is cancelled.
public protocol LaunchPrompt: Sendable {
    func ask(_ request: LaunchRequest) async -> ConfirmationAnswer
}
