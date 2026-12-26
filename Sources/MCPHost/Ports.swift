import Foundation
import SeatCore

/// One window as the window catalog describes it. Titles are untrusted data: they go to the agent
/// as JSON values and never influence the server.
public struct WindowDescription: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?
    public let appName: String?
    public let title: String?
    /// See `LeaseCandidate.identity`.
    public let identity: UInt64?
    /// Listed off screen, and not on screen since the app began, so nothing can be read in it until the person shows it once.
    public let isOnOtherSpace: Bool

    public init(
        window: WindowRef, bundleIdentifier: String?, appName: String?, title: String?, identity: UInt64? = nil, isOnOtherSpace: Bool = false
    ) {
        self.identity = identity
        self.isOnOtherSpace = isOnOtherSpace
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
    /// The element that limits the condition of `wait_for` can no longer be found.
    case staleElement
    /// Nothing tells the element that limits the condition of `wait_for` apart from others.
    case indistinctElement
    /// Minimized, hidden or on another Space, so there is no current picture of it.
    case windowNotVisible
    /// It is on a Space that was not shown since the app began, so nothing about it is known yet. The person has to show
    /// it once.
    case windowOnOtherSpace
    /// It could not be read this time; another try can succeed.
    case notReadable
    /// It has too many elements to be read in time, and another try does not help.
    case windowTooLarge
    /// No picture of this window can be made as long as it looks like this.
    case notCapturable
    /// Too many earlier pictures were never finished, so no new one is taken.
    case picturesUsedUp
    /// Nothing here can read the elements of this window.
    case noElements
}

/// The list of windows. The app adapts the window catalog to it and passes on every window with its
/// bundle identifier; the server hides the ones an agent may not know of.
public protocol WindowListing: Sendable {
    func windows() async throws(PerceptionError) -> [WindowDescription]
    /// Called at every `windows_list` and `window_lease`: the app then looks at the windows on screen in the background, so
    /// that they can be read once the person shows another Space. It never waits.
    func learn()
}

extension WindowListing {
    public func learn() {}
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
    /// The app does not answer when it is asked for the name of the element, so `label` is nil. The element can be addressed, and
    /// the agent is told that its name cannot be read.
    public let isNameUnanswered: Bool

    public init(ref: ElementRef, role: String, label: String?, value: String?, frame: WindowFrame?, isNameUnanswered: Bool = false) {
        self.ref = ref
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.isNameUnanswered = isNameUnanswered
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
    /// Nil when nothing here can read them. An empty list says that the window has none.
    public let elements: [ObservedElement]?
    public let image: ObservedImage?
    /// Nil when nothing is known to block the window.
    public let blockedBy: WindowBlocker?

    public init(elements: [ObservedElement]?, image: ObservedImage?, blockedBy: WindowBlocker? = nil) {
        self.elements = elements
        self.image = image
        self.blockedBy = blockedBy
    }
}

/// Reads a leased window. The server calls it only for the window the seat holds, bounds every
/// call and cancels its task at the limit.
public protocol WindowObserving: Sendable {
    func observe(_ window: WindowRef, includeImage: Bool) async throws(PerceptionError) -> WindowObservation
    /// Returns once `condition` holds, by the rules of `Condition`. What it returns must not contain
    /// the text of the condition. Driven by observers, never by polling; it ends its observation
    /// when its task is cancelled.
    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation
}

/// Who a program is, as far as its running code was proven to meet. An approval belongs to one of
/// these, so two programs share it only when both proved the same identity.
///
/// After an update, an `apple` or `team` program still proves the same identity: it stays approved,
/// or denied, until Polypointer quits. An update of a `program` is a different build, and the human
/// is asked again.
public enum LaunchIdentity: Hashable, Sendable {
    /// Part of macOS, signed by Apple.
    case apple(identifier: String)
    /// Signed with a certificate that Apple issued to this team.
    case team(identifier: String, team: String)
    /// Exactly this build of a program whose signer is not proven, such as one signed ad hoc.
    case program(hash: String)
}

/// The program that is the relay's parent process, read from the kernel and its code signature,
/// never from anything the client reports.
public struct LaunchingApp: Hashable, Sendable {
    /// What the program calls itself. Anyone can choose any name, so show it beside `identity`.
    public let claimedName: String
    public let path: String
    public let identity: LaunchIdentity

    public init(claimedName: String, path: String, identity: LaunchIdentity) {
        self.claimedName = claimedName
        self.path = path
        self.identity = identity
    }
}

public struct LaunchRequest: Hashable, Sendable {
    /// What the prompt must tell the human. The raw value is the English text; the prompt localizes
    /// it by case.
    public enum Caution: String, Hashable, Sendable, CaseIterable {
        case onlyTheParentIsKnown =
            "Any program of this user can start the relay. This is the program that is the relay's parent process now; which program is behind it is not known."
        case lastsUntilQuit = "Your answer applies until Polypointer quits."
        case signedAppsStayAllowedAfterAnUpdate =
            "If this program is signed by Apple or by an identified developer, your answer also covers its updates. If it is not, every new build asks again."
        case coversWhatItStarts =
            "Allowing it covers everything this program starts. For a shell or a script runtime, that is every script it runs."
    }

    public let app: LaunchingApp
    public let cautions = Caution.allCases

    public init(app: LaunchingApp) { self.app = app }
}

public enum LaunchAnswer: Hashable, Sendable {
    case approved, denied
    /// Nobody answered, for example because too many questions were open.
    case unanswered
    /// The human was not asked, because this program or others asked a short while ago. How long it has
    /// to wait can depend on the others, so no time is given.
    case onHold
}

/// Asks the human whether a launching app may connect agents. An implementation refuses
/// every input it can tell is not the person's, and closes the prompt when its task is cancelled.
public protocol LaunchPrompt: Sendable {
    /// Only `approved` and `denied` are remembered. The other answers refuse this connection, and a
    /// later one asks again.
    func ask(_ request: LaunchRequest) async -> LaunchAnswer
}
