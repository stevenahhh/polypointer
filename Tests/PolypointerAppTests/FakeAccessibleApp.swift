import ApplicationServices
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import Synchronization
@testable import AXDriver
@testable import PolypointerApp
@testable import SystemKit

/// What accessibility says about the app that shows `Desk.first`, under the real driver. Element `n` is a
/// reference that is equal only to itself; no process is contacted.
final class FakeAccessibleApp: AccessibilityCalls {
    struct Element: Sendable {
        var role: String
        var subrole: String?
        var label: String?
        var value: AXContent?
        var canPress = false
        var isField = false
        var settable: Set<AXSettable> = []
        var frame = CGRect(x: 510, y: 50, width: 80, height: 20)
        var scrollBar: Int32?
        var children: [Int32] = []
        /// Instead of the element that has this one as a child.
        var parent: Int32?
    }

    /// The element of `Desk.shownFirst`.
    static let window: Int32 = 2

    private struct State {
        var elements: [Int32: Element] = [FakeAccessibleApp.window: Element(role: "AXWindow", subrole: "AXStandardWindow", label: "A")]
        var defaultButton: Int32?
        var main = FakeAccessibleApp.window
        var saysWhoIsInFront = true
        var pressed: [Int32] = []
        var sets = 0
        var afterRead: (id: Int32, run: @Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var pressed: [Int32] { state.withLock { $0.pressed } }
    var hasActed: Bool { state.withLock { !$0.pressed.isEmpty || $0.sets > 0 } }

    func add(_ id: Int32, _ element: Element, to parent: Int32 = window) {
        state.withLock { state in
            state.elements[id] = element
            state.elements[parent]?.children.append(id)
        }
    }

    func addButton(_ id: Int32, _ label: String, to parent: Int32 = window) {
        add(id, Element(role: "AXButton", label: label, canPress: true), to: parent)
    }

    func change(_ id: Int32, _ change: (inout Element) -> Void) { state.withLock { change(&$0.elements[id]!) } }
    /// Runs once, right after somebody has read the value of the element.
    func afterNextRead(of id: Int32, _ run: @escaping @Sendable () -> Void) { state.withLock { $0.afterRead = (id, run) } }
    func setDefaultButton(_ id: Int32) { state.withLock { $0.defaultButton = id } }
    func stopAnsweringWhoIsInFront() { state.withLock { $0.saysWhoIsInFront = false } }
    func answerAgain() { state.withLock { $0.saysWhoIsInFront = true } }
    func setMain(_ id: Int32) { state.withLock { $0.main = id } }
    func text(of id: Int32) -> String? { state.withLock { $0.elements[id]?.value?.string } }

    func driver(_ services: SystemServices, _ clock: any EngineClock) -> AccessibilityDriver {
        AccessibilityDriver(calls: self, windows: services.catalog, focus: services.focus, lanes: services.lanes, clock: clock)
    }

    // MARK: AccessibilityCalls

    private static func id(_ element: AXElement) -> Int32 {
        var pid: pid_t = 0
        AXUIElementGetPid(element.raw, &pid)
        return pid
    }

    private static func reference(_ id: Int32) -> AXElement { AXElement(AXUIElementCreateApplication(id)) }

    private func find(_ element: AXElement) throws(AXCallFailure) -> Element {
        guard let found = state.withLock({ $0.elements[Self.id(element)] }) else { throw .invalidElement }
        return found
    }

    var isTrusted: Bool { true }

    func attributes(of element: AXElement) throws(AXCallFailure) -> AXAttributes {
        let found = try find(element)
        return AXAttributes(
            role: found.role, subrole: found.subrole, isSecure: found.subrole == "AXSecureTextField", label: found.label,
            frame: found.frame
        )
    }

    func value(of element: AXElement) throws(AXCallFailure) -> AXContent? {
        let value = try find(element).value
        let run = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.afterRead?.id == Self.id(element) else { return nil }
            defer { state.afterRead = nil }
            return state.afterRead?.run
        }
        run?()
        return value
    }

    func selection(of element: AXElement) throws(AXCallFailure) -> NSRange? {
        try find(element).isField ? NSRange(location: 0, length: 0) : nil
    }

    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool) {
        let children = try find(element).children
        return (children.prefix(limit).map(Self.reference), children.count <= limit)
    }

    func attributesAndChildren(of element: AXElement, limit: Int) throws(AXCallFailure) -> (attributes: AXAttributes, children: AXChildren?) {
        let attributes = try attributes(of: element)
        return (attributes, attributes.isSecure ? nil : Result { () throws(AXCallFailure) in try children(of: element, limit: limit) })
    }

    func canPress(_ element: AXElement) throws(AXCallFailure) -> Bool { try find(element).canPress }
    func canSet(_ attribute: AXSettable, of element: AXElement) throws(AXCallFailure) -> Bool {
        let found = try find(element)
        return found.isField || found.settable.contains(attribute)
    }

    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement? {
        let found = try find(element), id = Self.id(element)
        return state.withLock { state -> Int32? in
            switch link {
            case .parent: found.parent ?? state.elements.first { $0.value.children.contains(id) }?.key
            case .defaultButton: id == Self.window ? state.defaultButton : nil
            case .verticalScrollBar: found.scrollBar
            case .horizontalScrollBar: nil
            }
        }.map(Self.reference)
    }

    func windows(pid: Int32) throws(AXCallFailure) -> [AXElement] { [Self.reference(Self.window)] }
    func focusedWindow(pid: Int32) throws(AXCallFailure) -> AXElement? { nil }
    func mainWindow(pid: Int32) throws(AXCallFailure) -> AXElement? { Self.reference(state.withLock { $0.main }) }
    func focusedElement(pid: Int32) throws(AXCallFailure) -> AXElement? { nil }
    func element(at point: CGPoint, pid: Int32) throws(AXCallFailure) -> AXElement? { nil }
    /// The person is in another app.
    func selectedRows(of list: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement] { [] }
    func isModal(_ window: AXElement) throws(AXCallFailure) -> Bool { false }
    func isFrontmost(pid: Int32) throws(AXCallFailure) -> Bool {
        guard state.withLock({ $0.saysWhoIsInFront }) else { throw .cannotComplete }
        return false
    }

    /// The button shows that it was pressed.
    func press(_ element: AXElement) throws(AXCallFailure) {
        _ = try find(element)
        let id = Self.id(element)
        state.withLock { state in
            state.pressed.append(id)
            state.elements[id]?.value = .number(Double(state.pressed.count))
        }
    }

    func set(_ attribute: AXSettable, to content: AXContent, of element: AXElement) throws(AXCallFailure) {
        _ = try find(element)
        state.withLock { $0.sets += 1 }
        change(Self.id(element)) { field in
            field.value = attribute == .selectedText ? .text(content.string + (field.value?.string ?? "")) : content
        }
    }

    func observeChanges(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws(AXCallFailure) -> any Sendable { true }
}
