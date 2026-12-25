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

/// It never asks the own process, like `LiveAccessibility` and for the same reason: AppKit would answer on the
/// thread of the caller, which can end the app.
struct LiveAccessibilityCalls: AccessibilityCalls {
    /// Below the deadlines of the callers, so a stalled app normally returns an error and frees its lane.
    private static let messagingTimeout: Float = 0.5

    var isTrusted: Bool { AXIsProcessTrusted() }

    func attributes(of element: AXElement) throws(AXCallFailure) -> AXAttributes { try read(element, with: []).attributes }

    func attributesAndChildren(of element: AXElement, limit: Int) throws(AXCallFailure) -> (attributes: AXAttributes, children: AXChildren?) {
        let (attributes, others) = try read(element, with: [kAXChildrenAttribute])
        guard !attributes.isSecure else { return (attributes, nil) }
        // Of a long list only a part is wanted.
        let children = Self.children(from: others[0], limit: limit)
            ?? Result { () throws(AXCallFailure) in try self.children(of: element, limit: limit) }
        return (attributes, children)
    }

    /// Nil when there are more than `limit`.
    static func children(from value: AnyObject, limit: Int) -> AXChildren? {
        if let failure = error(in: value), !failure.isAbsence { return .failure(failure) }
        let children = (value as? [AXUIElement] ?? []).map(AXElement.init)
        return children.count <= limit ? .success((children, true)) : nil
    }

    /// What the driver asks of every element with one question, before the attributes it wants besides.
    static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXTitleUIElementAttribute,
        kAXPlaceholderValueAttribute, kAXIdentifierAttribute, kAXEnabledAttribute, kAXSelectedAttribute,
        kAXExpandedAttribute, kAXDisclosingAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ]

    private func read(_ element: AXElement, with others: [String]) throws(AXCallFailure) -> (attributes: AXAttributes, others: [AnyObject]) {
        let (found, values) = try answers(of: element, with: others)
        return (try labelled(Self.attributes(from: found), from: found), values)
    }

    /// The answers of the app to the one question, by attribute, and those of `others` in their order.
    func answers(of element: AXElement, with others: [String]) throws(AXCallFailure) -> (found: [String: AnyObject], others: [AnyObject]) {
        let names = Self.names + others
        var copied: CFArray?
        try check(AXUIElementCopyMultipleAttributeValues(ready(element), names as CFArray, [], &copied))
        guard let values = copied as? [AnyObject], values.count == names.count else { throw AXCallFailure(.failure) }
        return (Dictionary(uniqueKeysWithValues: zip(names, values)), Array(values.suffix(others.count)))
    }

    /// With the name that another element or the placeholder gives, when the element has none of its own.
    func labelled(_ attributes: AXAttributes, from found: [String: AnyObject]) throws(AXCallFailure) -> AXAttributes {
        var attributes = attributes
        // A name that comes first and is not answered hides every later one: the element has no name, and nobody may take the next as its.
        guard attributes.label == nil, !attributes.unread.contains(.label), !attributes.unanswered.contains(.label) else { return attributes }
        do {
            attributes.label = try title(from: found[kAXTitleUIElementAttribute])
        } catch {
            guard error != .cannotComplete, error != .permissionMissing else { throw error }
            attributes.unread.insert(.label)
            return attributes
        }
        let others = attributes.label == nil ? [kAXTitleUIElementAttribute, kAXPlaceholderValueAttribute] : []
        if others.contains(where: { Self.isUnread($0, in: found, naming: true) }) {
            attributes.unread.insert(.label)
        } else if others.contains(where: { Self.isUnanswered($0, in: found) }) {
            attributes.unanswered.insert(.label)
            return attributes
        }
        attributes.label = attributes.label ?? Self.string(kAXPlaceholderValueAttribute, in: found)
        return attributes
    }

    private static func string(_ name: String, in found: [String: AnyObject]) -> String? {
        (found[name] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// An attribute that could not be read is an error value in its place, and so is one that the
    /// element does not have.
    private static func isUnread(_ name: String, in found: [String: AnyObject], naming: Bool = false) -> Bool {
        error(in: found[name]).map { !$0.isAbsence && !(naming && $0.isUnanswered) } ?? false
    }

    private static func isUnanswered(_ name: String, in found: [String: AnyObject]) -> Bool {
        error(in: found[name])?.isUnanswered == true
    }

    static func attributes(from found: [String: AnyObject]) throws(AXCallFailure) -> AXAttributes {
        func string(_ name: String) -> String? { Self.string(name, in: found) }

        guard let role = string(kAXRoleAttribute) else {
            throw error(in: found[kAXRoleAttribute]) ?? AXCallFailure(.noValue)
        }
        let subrole = string(kAXSubroleAttribute)
        func isUnread(_ name: String) -> Bool { Self.isUnread(name, in: found) }
        func isNamingUnread(_ name: String) -> Bool { Self.isUnread(name, in: found, naming: true) }
        func isUnanswered(_ name: String) -> Bool { Self.isUnanswered(name, in: found) }
        var attributes = AXAttributes(role: role, subrole: subrole)
        attributes.isSecure = subrole == kAXSecureTextFieldSubrole || isUnread(kAXSubroleAttribute)
        attributes.label = string(kAXTitleAttribute) ?? string(kAXDescriptionAttribute)
        attributes.identifier = string(kAXIdentifierAttribute)
        attributes.isEnabled = found[kAXEnabledAttribute] as? Bool ?? true
        attributes.isSelected = found[kAXSelectedAttribute] as? Bool
        attributes.isExpanded = found[kAXExpandedAttribute] as? Bool ?? found[kAXDisclosingAttribute] as? Bool
        // The first name that an element has counts, so one that is unread hides which it would be.
        if isNamingUnread(kAXTitleAttribute) || attributes.label == nil && isNamingUnread(kAXDescriptionAttribute) {
            attributes.label = nil
            attributes.unread.insert(.label)
        } else if isUnanswered(kAXTitleAttribute) || attributes.label == nil && isUnanswered(kAXDescriptionAttribute) {
            attributes.label = nil
            attributes.unanswered.insert(.label)
        }
        if isNamingUnread(kAXIdentifierAttribute) {
            attributes.unread.insert(.identifier)
        } else if isUnanswered(kAXIdentifierAttribute) {
            attributes.unanswered.insert(.identifier)
        }
        if isUnread(kAXEnabledAttribute) { attributes.unread.insert(.isEnabled) }
        if isUnread(kAXSelectedAttribute) { attributes.unread.insert(.isSelected) }
        if isUnread(kAXExpandedAttribute) || attributes.isExpanded == nil && isUnread(kAXDisclosingAttribute) {
            attributes.isExpanded = nil
            attributes.unread.insert(.isExpanded)
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        if let position = axValue(found[kAXPositionAttribute]), AXValueGetValue(position, .cgPoint, &origin),
           let extent = axValue(found[kAXSizeAttribute]), AXValueGetValue(extent, .cgSize, &size) {
            attributes.frame = CGRect(origin: origin, size: size)
        }
        return attributes
    }

    func value(of element: AXElement) throws(AXCallFailure) -> AXContent? {
        Self.content(try copy(kAXValueAttribute, of: element))
    }

    private static func content(_ value: AnyObject?) -> AXContent? {
        if let text = value as? String { return .text(text) }
        if let text = value as? NSAttributedString { return .text(text.string) }
        return (value as? NSNumber).map { .number($0.doubleValue) }
    }

    func selection(of element: AXElement) throws(AXCallFailure) -> NSRange? {
        var range = CFRange()
        guard let value = Self.axValue(try copy(kAXSelectedTextRangeAttribute, of: element)),
              AXValueGetValue(value, .cfRange, &range), range.location >= 0, range.length >= 0
        else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// Of a long list the visible part is worth more than the beginning.
    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool) {
        let first = try list(kAXChildrenAttribute, of: element, limit: limit + 1)
        guard first.count > limit else { return (first, true) }
        for name in [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute] {
            let visible = try list(name, of: element, limit: limit)
            if !visible.isEmpty { return (visible, false) }
        }
        return (Array(first.prefix(limit)), false)
    }

    /// A table and an outline name their selected rows, a list and a browser their selected children.
    func selectedRows(of list: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement] {
        let rows = try self.list(kAXSelectedRowsAttribute, of: list, limit: limit)
        return rows.isEmpty ? try self.list(kAXSelectedChildrenAttribute, of: list, limit: limit) : rows
    }

    func canPress(_ element: AXElement) throws(AXCallFailure) -> Bool {
        var names: CFArray?
        guard try answers(AXUIElementCopyActionNames(ready(element), &names)) else { return false }
        return (names as? [String])?.contains(kAXPressAction) ?? false
    }

    func canSet(_ attribute: AXSettable, of element: AXElement) throws(AXCallFailure) -> Bool {
        var settable = DarwinBoolean(false)
        guard try answers(AXUIElementIsAttributeSettable(ready(element), attribute.name as CFString, &settable)) else {
            return false
        }
        return settable.boolValue
    }

    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement? {
        let name = switch link {
        case .parent: kAXParentAttribute
        case .defaultButton: kAXDefaultButtonAttribute
        case .verticalScrollBar: kAXVerticalScrollBarAttribute
        case .horizontalScrollBar: kAXHorizontalScrollBarAttribute
        }
        return Self.element(try copy(name, of: element))
    }

    func windows(pid: Int32) throws(AXCallFailure) -> [AXElement] { try list(kAXWindowsAttribute, of: application(pid), limit: 300) }

    func focusedWindow(pid: Int32) throws(AXCallFailure) -> AXElement? {
        Self.element(try copy(kAXFocusedWindowAttribute, of: application(pid)))
    }

    func mainWindow(pid: Int32) throws(AXCallFailure) -> AXElement? {
        Self.element(try copy(kAXMainWindowAttribute, of: application(pid)))
    }

    func focusedElement(pid: Int32) throws(AXCallFailure) -> AXElement? {
        Self.element(try copy(kAXFocusedUIElementAttribute, of: application(pid)))
    }

    func isModal(_ window: AXElement) throws(AXCallFailure) -> Bool { try copy(kAXModalAttribute, of: window) as? Bool ?? false }

    func element(at point: CGPoint, pid: Int32) throws(AXCallFailure) -> AXElement? {
        var found: AXUIElement?
        let error = try AXUIElementCopyElementAtPosition(ready(application(pid)), Float(point.x), Float(point.y), &found)
        return try answers(error) ? found.map(AXElement.init) : nil
    }

    func isFrontmost(pid: Int32) throws(AXCallFailure) -> Bool {
        try copy(kAXFrontmostAttribute, of: application(pid)) as? Bool ?? false
    }

    func press(_ element: AXElement) throws(AXCallFailure) {
        try check(AXUIElementPerformAction(ready(element), kAXPressAction as CFString))
    }

    func set(_ attribute: AXSettable, to content: AXContent, of element: AXElement) throws(AXCallFailure) {
        let value: CFTypeRef = switch content {
        case .text(let text): text as CFString
        case .number(let number): attribute == .selected || attribute == .main ? (number != 0) as CFBoolean : number as CFNumber
        }
        try check(AXUIElementSetAttributeValue(ready(element), attribute.name as CFString, value))
    }

    func observeChanges(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws(AXCallFailure) -> any Sendable {
        try ChangeObservation(pid: pid, application: ready(application(pid)), handler: onChange)
    }

    private func application(_ pid: Int32) -> AXElement { AXElement(AXUIElementCreateApplication(pid)) }

    /// Every call takes its element from here. The timeout belongs to one reference, not to every reference of
    /// the same element.
    private func ready(_ element: AXElement) throws(AXCallFailure) -> AXUIElement {
        var pid: pid_t = 0
        try check(AXUIElementGetPid(element.raw, &pid))
        guard pid != getpid() else { throw .ownProcess }
        AXUIElementSetMessagingTimeout(element.raw, Self.messagingTimeout)
        return element.raw
    }

    private func check(_ error: AXError) throws(AXCallFailure) {
        guard error == .success else { throw AXCallFailure(error) }
    }

    /// False when the element does not have what was asked for.
    private func answers(_ error: AXError) throws(AXCallFailure) -> Bool {
        if AXCallFailure(error).isAbsence { return false }
        try check(error)
        return true
    }

    private func copy(_ name: String, of element: AXElement) throws(AXCallFailure) -> CFTypeRef? {
        var value: CFTypeRef?
        return try answers(AXUIElementCopyAttributeValue(ready(element), name as CFString, &value)) ? value : nil
    }

    private func list(_ name: String, of element: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement] {
        var values: CFArray?
        let error = try AXUIElementCopyAttributeValues(ready(element), name as CFString, 0, limit, &values)
        if error == .illegalArgument {
            // An empty list has no index 0, which some apps answer like this.
            var count: CFIndex = -1
            try check(AXUIElementGetAttributeValueCount(ready(element), name as CFString, &count))
            guard count == 0 else { throw AXCallFailure(error) }
            return []
        }
        guard try answers(error) else { return [] }
        return (values as? [AXUIElement] ?? []).map(AXElement.init)
    }

    /// The text of the element that serves as a title. Only static text has its text as the value.
    private func title(from reference: AnyObject?) throws(AXCallFailure) -> String? {
        guard let element = Self.element(reference) else { return nil }
        if let title = try copy(kAXTitleAttribute, of: element) as? String, !title.isEmpty { return title }
        guard try copy(kAXRoleAttribute, of: element) as? String == kAXStaticTextRole else { return nil }
        return try copy(kAXValueAttribute, of: element) as? String
    }

    private static func element(_ value: CFTypeRef?) -> AXElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXElement(value as! AXUIElement)
    }

    private static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    /// The error that stands in place of an attribute read together with others.
    private static func error(in value: AnyObject?) -> AXCallFailure? {
        var error = AXError.success
        guard let value = axValue(value), AXValueGetValue(value, .axError, &error) else { return nil }
        return AXCallFailure(error)
    }
}

private extension AXSettable {
    var name: String {
        switch self {
        case .value: kAXValueAttribute
        case .selectedText: kAXSelectedTextAttribute
        case .selected: kAXSelectedAttribute
        case .main: kAXMainAttribute
        }
    }
}

/// Receives notifications on the main run loop, where the handler only wakes a waiting task. It is
/// silent while nothing changes.
private final class ChangeObservation: @unchecked Sendable {
    private final class Handler: Sendable {
        let run: @Sendable () -> Void

        init(_ run: @escaping @Sendable () -> Void) { self.run = run }
    }

    private struct Subscription: @unchecked Sendable {
        let observer: AXObserver
        let handler: Handler
    }

    private static let notifications = [
        kAXValueChangedNotification, kAXTitleChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
        kAXLayoutChangedNotification, kAXRowCountChangedNotification, kAXSelectedChildrenChangedNotification,
        kAXSelectedRowsChangedNotification, kAXSheetCreatedNotification, kAXWindowCreatedNotification,
    ]

    private let subscription: Subscription

    init(pid: Int32, application: AXUIElement, handler: @escaping @Sendable () -> Void) throws(AXCallFailure) {
        var created: AXObserver?
        let error = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue().run()
        }, &created)
        guard error == .success, let created else { throw AXCallFailure(error == .success ? .failure : error) }
        subscription = Subscription(observer: created, handler: Handler(handler))
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        let context = Unmanaged.passUnretained(subscription.handler).toOpaque()
        var accepted = false
        for name in Self.notifications {
            let error = AXObserverAddNotification(created, application, name as CFString, context)
            if error == .success { accepted = true }
            if error == .cannotComplete || error == .apiDisabled { throw AXCallFailure(error) }
        }
        guard accepted else { throw AXCallFailure(.notificationUnsupported) }
    }

    /// The handler lives until the source is gone from the run loop that calls it.
    deinit {
        let last = subscription
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(last.observer), .commonModes)
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
