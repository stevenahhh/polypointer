import ApplicationServices
import Foundation
import SystemKit

/// An error code of the accessibility API. After an action it does not say that nothing happened.
struct AXCallFailure: Error, Hashable {
    let code: Int32

    init(_ error: AXError) { self.init(code: error.rawValue) }
    private init(code: Int32) { self.code = code }

    /// The app did not answer in time, or messaging failed.
    static let cannotComplete = AXCallFailure(.cannotComplete)
    static let invalidElement = AXCallFailure(.invalidUIElement)
    static let permissionMissing = AXCallFailure(.apiDisabled)
    /// Not a code of the system.
    static let ownProcess = AXCallFailure(code: .min)

    /// kAXErrorFailure, "A system error occurred": what AppKit answers, always, for the description and the identifier of a plain text view
    /// in a scroll view, while it tells its role, value and the rest (screen run 19). The element did not tell; that is no more than that,
    /// and it is the same at every look. It counts only for an attribute that names an element, and only in a read that gave the role. Every
    /// other number, and every other attribute, stays unread.
    var isUnanswered: Bool { code == AXError.failure.rawValue }

    /// Whether the element simply does not have what was asked for.
    var isAbsence: Bool {
        [AXError.noValue, .attributeUnsupported, .actionUnsupported, .notImplemented].contains { $0.rawValue == code }
    }
}

extension AccessibilityDriver {
    /// Whether an answer of an app to the question for one attribute says that the element has none. For `ProbeDriver ax-live
    /// --windows`, which logs what AppKit answers next to this rule. A number that is no code of AXError.h says nothing of the kind.
    @_spi(ContentCase) public static func isAbsence(code: Int32) -> Bool {
        AXError(rawValue: code).map { AXCallFailure($0).isAbsence } ?? false
    }
}

enum AXContent: Hashable, Sendable {
    case text(String)
    case number(Double)
}

enum AXPart: Hashable, Sendable { case label, identifier, value, isEnabled, isSelected, isExpanded }

/// What is read of an element in one call. The value is not part of it: whether it may be read
/// depends on `isSecure`.
struct AXAttributes: Hashable, Sendable {
    var role: String
    var subrole: String?
    /// A secure text field, or an element that did not say whether it is one.
    var isSecure = false
    var label: String?
    var identifier: String?
    var isEnabled = true
    var isSelected: Bool?
    var isExpanded: Bool?
    /// In global points, origin at the top left of the main display.
    var frame: CGRect?
    /// What the element has but did not tell. It reads as nothing above, or as enabled.
    var unread: Set<AXPart> = []
    /// The name or identifier that the app answers with kAXErrorFailure, as it does every time. Only an equal state at both looks is the same
    /// element. It reads as nothing above, like a name that the element does not have, and it is never safer than one.
    var unanswered: Set<AXPart> = []
}

typealias AXChildren = Result<(elements: [AXElement], isAll: Bool), AXCallFailure>

enum AXSettable: Hashable, Sendable { case value, selectedText, selected, main }

enum AXLink: Hashable, Sendable { case parent, defaultButton, verticalScrollBar, horizontalScrollBar }

/// The accessibility functions this driver uses. All but `isTrusted` block on another process and
/// run only on its lane.
protocol AccessibilityCalls: Sendable {
    var isTrusted: Bool { get }
    func attributes(of element: AXElement) throws(AXCallFailure) -> AXAttributes
    /// Never call it for a secure text field.
    func value(of element: AXElement) throws(AXCallFailure) -> AXContent?
    /// The caret or selection, in UTF-16 units.
    func selection(of element: AXElement) throws(AXCallFailure) -> NSRange?
    /// At most `limit` children; `isAll` is false when there are more.
    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool)
    /// The attributes and the children with one question. The children are nil for a secure text field, whose
    /// parts would tell the length of its value.
    func attributesAndChildren(of element: AXElement, limit: Int) throws(AXCallFailure) -> (attributes: AXAttributes, children: AXChildren?)
    /// At most `limit`, also those that the children leave out. Empty for a list that tells no selection.
    func selectedRows(of list: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement]
    func canPress(_ element: AXElement) throws(AXCallFailure) -> Bool
    func canSet(_ attribute: AXSettable, of element: AXElement) throws(AXCallFailure) -> Bool
    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement?
    func windows(pid: Int32) throws(AXCallFailure) -> [AXElement]
    func focusedWindow(pid: Int32) throws(AXCallFailure) -> AXElement?
    func mainWindow(pid: Int32) throws(AXCallFailure) -> AXElement?
    func focusedElement(pid: Int32) throws(AXCallFailure) -> AXElement?
    /// Whether the window holds up every other window of its app.
    func isModal(_ window: AXElement) throws(AXCallFailure) -> Bool
    /// The element of the app at a global point. A window of the same app that lies in front hides what is behind it.
    func element(at point: CGPoint, pid: Int32) throws(AXCallFailure) -> AXElement?
    func isFrontmost(pid: Int32) throws(AXCallFailure) -> Bool
    func press(_ element: AXElement) throws(AXCallFailure)
    func set(_ attribute: AXSettable, to content: AXContent, of element: AXElement) throws(AXCallFailure)
    /// Reports changes of content anywhere in the app until the result is released.
    func observeChanges(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws(AXCallFailure) -> any Sendable
}
