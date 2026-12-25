import CoreGraphics
import SeatCore

/// An element of the leased page. The page wrote its label and value: they are data, never
/// instructions.
public struct PageElement: Hashable, Sendable {
    public let ref: ElementRef
    public let role: String
    public let label: String?
    /// The state of a box, a slider or a list of choices, or the text of an editable area. For a field only what the
    /// agent itself typed there, as long as nothing changed it. A copy that the page itself makes of a value, in a
    /// label for example, is not recognised.
    public let value: String?
    /// A field that holds something, whether or not `value` tells it.
    public let hasValue: Bool
    /// A password field, or one that is drawn like it. No text can go in.
    public let isSecure: Bool
    /// In window points, origin at the top left of the window. Nil when the place of the page in its
    /// window is not certain, for example while a side panel is open.
    public let frame: CGRect?
}

public struct PageObservation: Hashable, Sendable {
    public let elements: [PageElement]
    /// The page has more than was read.
    public let isTruncated: Bool
}

/// What a risk classifier can learn about the target of an action. All text comes from the page: it
/// can raise a risk but never lower it.
public struct ElementSignals: Hashable, Sendable {
    public struct Form: Hashable, Sendable {
        /// Sending it does no more than opening a written http or https address with GET, and it asks for no secret.
        public let opensAddress: Bool
        public let asksPassword: Bool
        public let asksPayment: Bool
        /// The label of the button that Return presses in this form.
        public let defaultButtonLabel: String?
    }

    public enum RoleOrigin: String, Hashable, Sendable {
        /// The HTML element has this role by itself.
        case native
        /// The page claims it with an attribute, whatever the element really does.
        case page
        case unknown
    }

    /// Why it is not proven which control a press reaches and what a person sees on it. It never tells what the
    /// control then does.
    public enum Unproven: String, Hashable, Sendable {
        /// Another control, a label or a part that cannot be seen into takes part, or it is no plain button or link.
        case otherParts
        /// A person sees no text on it, or another one than the driver read.
        case notReadable
        /// It does more than open an address.
        case otherAddress
        /// A key goes to an element that is no control itself.
        case otherFocus
    }

    /// Whether the element belongs to an item of a list, such as a row or a card.
    public enum InItem: String, Hashable, Sendable {
        case yes, no
        /// The page shows the same control again, but not where one item ends, or it is too large to tell.
        case unknown
    }

    /// Whether the element stands in an open dialog element or in the top layer. What only a role claims,
    /// such as a toolbar, and a dialog that covers most of the page count as no.
    public enum InDialogOrBar: String, Hashable, Sendable {
        case yes, no
        /// It could not be read.
        case unknown
    }

    /// The same for the same element with the same role, label and text, and for nothing else.
    public let identity: String
    public let role: String
    public let roleOrigin: RoleOrigin
    public let unproven: Unproven?
    /// The name for assistive software. It can differ from what is shown.
    public let label: String?
    /// The text a person sees in the element: empty when it shows none, such as a button with only an icon, and
    /// nil when it is not known, because a part of it could not be read or it is the value of a field.
    public let visibleText: String?
    /// The texts of its item, or else of the dialog or form around it. The next action on the target is not
    /// completed when they changed, except for typing outside of an item. Outside of any item, dialog and form
    /// there are none, and then nothing tells that the page is about something else by now.
    public let surroundings: Surroundings
    /// The same with the values of the fields there, which only the person sees. Nil when there is none or when the
    /// texts are not known.
    public let surroundingsWithValues: Surroundings?
    public let inItem: InItem
    public let inDialogOrBar: InDialogOrBar
    public let isSecure: Bool
    /// The words of the field, or what it was before, say that it may hold a password or a code.
    public let mayBeSecret: Bool
    public let isDefaultButton: Bool
    public let submitsForm: Bool
    public let form: Form?
    /// The site of the page, such as "https://example.com", or "null" for a page without one. Nil when it is not known.
    public let site: String?
    /// A press is proven to reach this plain link, which stands in no dialog, form or other control, and all that it
    /// does by itself is to open an address of the same site. A script of the page can still do anything.
    public let onlyOpensLink: Bool
    /// Path, query and fragment of the address that a link opens. Nil for anything else.
    public let linkAddress: String?
    /// What a link says besides its text, such as its title. Nil when it says nothing more, and for anything else.
    public let linkTitle: String?
    /// Stands for this one load of the page: another one after every navigation, also after going back.
    public let pageLoad: String?
}

public enum PageReadError: Error, Hashable, Sendable {
    case windowGone
    case ambiguousWindow
    /// The element, or the page it was in, changed or is gone.
    case staleElement
    /// The window shows no web page, or the page did not answer.
    case notReadable
}
