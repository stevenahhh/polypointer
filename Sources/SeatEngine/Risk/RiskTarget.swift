import SeatCore

/// What the classifier knows about the element an action would reach. All text and every role comes
/// from the app or the page: it is data, and none of it approves anything.
public struct RiskTarget: Hashable, Sendable {
    public struct Form: Hashable, Sendable {
        public let asksPassword: Bool
        public let asksPayment: Bool
        /// The label of the button that Return presses in this form.
        public let defaultButtonLabel: String?

        public init(asksPassword: Bool, asksPayment: Bool, defaultButtonLabel: String?) {
            self.asksPassword = asksPassword
            self.asksPayment = asksPayment
            self.defaultButtonLabel = defaultButtonLabel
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

    public init(
        identity: String, role: String, roleOrigin: RoleOrigin, takesInsertedText: Bool,
        label: String?, visibleText: String?, surroundings: Surroundings, inItem: InItem,
        inDialogOrBar: InDialogOrBar, isSecure: Bool,
        isDefaultButton: Bool, submitsForm: Bool, form: Form?, alsoActs: [RiskTarget]? = nil,
        mayBeSecret: Bool = false, surroundingsWithValues: Surroundings? = nil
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
    }
}

/// Looks up what an action would reach. The app connects it to the driver of the window.
public protocol RiskTargetResolving: Sendable {
    /// The element now, or the focused element when `target` is nil. Nil when it is not known.
    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget?
}
