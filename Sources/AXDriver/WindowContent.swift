import CoreGraphics
import SeatCore

/// An element of a leased window as an agent may see it.
public struct ElementSnapshot: Hashable, Sendable {
    public let ref: ElementRef
    /// The accessibility role; `AXSecureTextField` for a secure text field, whose value is never read.
    public let role: String
    public let label: String?
    public let value: String?
    public let isEnabled: Bool
    /// The app answers with an error when asked for the name of the element, as it does every time, so `label` is nil. It can be addressed.
    public let isNameUnanswered: Bool
    /// Nil when the element cannot be selected.
    public let isSelected: Bool?
    /// Nil when the element cannot be expanded.
    public let isExpanded: Bool?
    /// In points, relative to the top left of the window.
    public let frame: CGRect?
    /// False when nothing tells the element from another one, such as one of two buttons without a
    /// name. No action on it begins, and observing again does not change that.
    public let isDistinct: Bool
}

/// Labels and values are the user's content. Descriptions and mirrors leave them out.
extension ElementSnapshot: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror { Mirror(self, children: ["ref": ref, "role": role], displayStyle: .struct) }
    public var description: String { "\(role)(\(ref.token))" }
    public var debugDescription: String { description }
}

public struct WindowContent: Hashable, Sendable {
    /// In reading order; the first one is the window.
    public let elements: [ElementSnapshot]
    /// False when elements or parts of long texts were left out, or an element could not be read or did not answer for its name.
    public let isComplete: Bool
    /// What has to be closed before the rest of the window can be used. Nil also when that could not be read.
    public let blockedBy: WindowBlocker?
}

public enum AXPerceptionError: Error, Hashable, Sendable {
    case permissionMissing
    /// The app quit, or it shows no such window.
    case windowGone
    /// It is listed, but no match ever found it on screen, and the app names only the windows of the Space on screen. The
    /// person has to show it once.
    case windowOnOtherSpace
    /// It is a tab that is not selected. Only the person can select it.
    case tabNotSelected
    /// The element is in the tab bar of the window. Only the person changes tabs.
    case tabBar
    /// Another window of the app has the same frame and title, as tabs with equal titles do.
    case ambiguousWindow
    /// The element was replaced or changed what it is, or it is not known which one is meant.
    case staleElement
    /// Nothing tells the element from another one. Observing again does not help.
    case indistinctElement
    /// The app did not answer or does not show the window, or its windows kept changing.
    case notReadable
    /// The app needs too long to tell all elements of the window. Observing again does not help.
    case windowTooLarge
}
