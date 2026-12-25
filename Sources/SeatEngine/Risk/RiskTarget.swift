import SeatCore

/// What the classifier knows about the element an action would reach. All text and every role comes
/// from the app or the page: it is data, and none of it approves anything.
public struct RiskTarget: Hashable, Sendable {
    public struct Form: Hashable, Sendable {
        public let asksPassword: Bool
        public let asksPayment: Bool
        /// The label of the button that Return presses in this form.
        public let defaultButtonLabel: String?
        /// It has a written http or https address, and both the form and the button that sends it use GET.
        public let opensAddress: Bool

        public init(asksPassword: Bool, asksPayment: Bool, defaultButtonLabel: String?, opensAddress: Bool = false) {
            self.asksPassword = asksPassword
            self.asksPayment = asksPayment
            self.defaultButtonLabel = defaultButtonLabel
            self.opensAddress = opensAddress
        }
    }

    /// Who says that the element has its role. Pages and apps can claim any role.
    public enum RoleOrigin: Hashable, Sendable {
        /// The driver has proof that the element has this role by itself.
        case native
        case page
        case unknown
    }

    /// Whether the element belongs to an item of a list, such as a row or a card. There a harmless name
    /// acts on the item: Cancel beside an order cancels the order.
    public enum InItem: Hashable, Sendable {
        case yes, no
        /// The driver cannot tell. It counts as yes.
        case unknown
    }

    /// Whether the element stands in a dialog, sheet, popover or toolbar, or is the button that closes a
    /// window. Only there Cancel, Close and Save are known to act on that alone. A role that a page only
    /// claims is no proof of it, so such a place is unknown.
    public enum InDialogOrBar: Hashable, Sendable {
        case yes, no
        /// The driver cannot tell. It counts as no.
        case unknown
    }

    /// Why a driver could not prove what a press on the control reaches.
    public enum Unproven: Hashable, Sendable {
        /// Another control, a label or a part that cannot be seen into takes part, or it is no plain button or link.
        case otherParts
        /// What a person sees on it is no text, or not the text that the driver read. An icon, for example.
        case notReadable
        /// It does more than open an address or run its own button: ping, another window, a file, another app.
        case otherAddress
        /// A key goes to an element that is not itself the control which the key presses.
        case otherFocus
    }

    /// The same for the same element and for nothing else.
    public let identity: String
    /// As the driver names it: an accessibility role such as `AXButton`, or a page role such as `button`.
    public let role: String
    public let roleOrigin: RoleOrigin
    /// The driver vouches that text can be inserted without a key press. It says nothing about keys,
    /// clicks and drops: a terminal and an embedded web page look like a text field too.
    public let takesInsertedText: Bool
    /// The name for assistive software. It can differ from what is shown.
    public let label: String?
    /// Empty when the element shows no text. Nil when that is not known, and then its name makes nothing harmless.
    public let visibleText: String?
    public let surroundings: Surroundings
    /// The same with the values of the fields around it, which the person sees when the action sends something. Nil
    /// when none was left out of `surroundings`. Never with the value of a field that is or may be secret.
    public let surroundingsWithValues: Surroundings?
    public let inItem: InItem
    public let inDialogOrBar: InDialogOrBar
    public let isSecure: Bool
    /// The words of the field, or what it was before, say that it may hold a password or a code. Typing asks.
    public let mayBeSecret: Bool
    public let isDefaultButton: Bool
    public let submitsForm: Bool
    public let form: Form?
    /// The other controls that a press on this one sets off as well, such as the link of the card a button
    /// stands in. Empty when the driver looked and there are none, as for almost every target; nil when it
    /// cannot tell, and then every action that presses something is refused. It gives them all, each with its name and with none of
    /// its own. Their surroundings are shown and compared with those of the target.
    public let alsoActs: [RiskTarget]?
    /// Nil when it is proven which control a press reaches, or when the driver does not work by proof. With a
    /// reason the person is asked, and `alsoActs` may be nil without a refusal. It never tells what the control does.
    public let unproven: Unproven?
    /// The site of the page it is in, such as "https://example.com". Nil outside of a page.
    public let site: String?
    /// Stands for this one load of the page. Another load of the same address has another one, also after going back.
    public let pageLoad: String?
    /// A press is proven to reach this plain link, which stands in no dialog, form or other control, and all that it
    /// does by itself is to open a http or https address of the same site. That can still act, such as logging out, and so
    /// can a script of the page.
    public let onlyOpensLink: Bool
    /// Path, query and fragment of the address that a link opens. Nil for anything else.
    public let linkAddress: String?
    /// What a link says besides its text, such as its title. Nil when it says nothing more, and for anything else.
    public let linkTitle: String?

    public init(
        identity: String, role: String, roleOrigin: RoleOrigin, takesInsertedText: Bool,
        label: String?, visibleText: String?, surroundings: Surroundings, inItem: InItem,
        inDialogOrBar: InDialogOrBar, isSecure: Bool,
        isDefaultButton: Bool, submitsForm: Bool, form: Form?, alsoActs: [RiskTarget]? = nil,
        unproven: Unproven? = nil, mayBeSecret: Bool = false, surroundingsWithValues: Surroundings? = nil,
        site: String? = nil, onlyOpensLink: Bool = false, linkAddress: String? = nil, linkTitle: String? = nil, pageLoad: String? = nil
    ) {
        self.identity = identity
        self.role = role
        self.roleOrigin = roleOrigin
        self.takesInsertedText = takesInsertedText
        self.label = label
        self.visibleText = visibleText
        self.surroundings = surroundings
        self.surroundingsWithValues = surroundingsWithValues
        self.inItem = inItem
        self.inDialogOrBar = inDialogOrBar
        self.isSecure = isSecure
        self.mayBeSecret = mayBeSecret
        self.isDefaultButton = isDefaultButton
        self.submitsForm = submitsForm
        self.form = form
        self.alsoActs = alsoActs
        self.unproven = unproven
        self.site = site
        self.onlyOpensLink = onlyOpensLink
        self.linkAddress = linkAddress
        self.linkTitle = linkTitle
        self.pageLoad = pageLoad
    }
}

/// Looks up what an action would reach. The app connects it to the driver of the window.
public protocol RiskTargetResolving: Sendable {
    /// The element now, or the focused element when `target` is nil. Nil when it is not known.
    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget?
}
