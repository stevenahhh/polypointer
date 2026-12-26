import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit
import Testing
@testable import AXDriver

/// Forwards to the fake app and changes something right before one chosen call of the last look.
final class SteppedCalls: AccessibilityCalls, WindowLocating {
    private struct State {
        var isArmed = false
        var index = 0
        var names: [String] = []
        /// The element a call reads, negative when it reads the value and not the attributes, or 0.
        var read: [Int32] = []
        var change: (@Sendable () -> Void)?
    }

    private let app: FakeApp
    private let state = Mutex(State())

    init(_ app: FakeApp) { self.app = app }

    /// The calls since `arm`, up to the one that acts.
    var names: [String] { state.withLock { $0.names } }

    var read: [Int32] { state.withLock { $0.read } }

    func arm(before index: Int, _ change: @escaping @Sendable () -> Void) {
        state.withLock { $0 = State(isArmed: true, index: index, change: change) }
    }

    private func step(_ name: String, reads element: AXElement? = nil) {
        let change: (@Sendable () -> Void)? = state.withLock { state in
            guard state.isArmed else { return nil }
            state.names.append(name)
            state.read.append(element.map(FakeApp.id).map { name == "value" ? -$0 : $0 } ?? 0)
            if name == "act" { state.isArmed = false }
            return state.names.count - 1 == state.index ? state.change : nil
        }
        change?()
    }

    var isTrusted: Bool { true }
    func attributes(of element: AXElement) throws(AXCallFailure) -> AXAttributes { step("attributes", reads: element); return try app.attributes(of: element) }
    func value(of element: AXElement) throws(AXCallFailure) -> AXContent? { step("value", reads: element); return try app.value(of: element) }
    func selection(of element: AXElement) throws(AXCallFailure) -> NSRange? { step("selection"); return try app.selection(of: element) }
    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool) {
        step("children")
        return try app.children(of: element, limit: limit)
    }
    func attributesAndChildren(of element: AXElement, limit: Int) throws(AXCallFailure) -> (attributes: AXAttributes, children: AXChildren?) {
        step("attributes", reads: element)
        return try app.attributesAndChildren(of: element, limit: limit)
    }
    func canPress(_ element: AXElement) throws(AXCallFailure) -> Bool { step("canPress"); return try app.canPress(element) }
    func canSet(_ attribute: AXSettable, of element: AXElement) throws(AXCallFailure) -> Bool {
        step("canSet")
        return try app.canSet(attribute, of: element)
    }
    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement? { step("link"); return try app.element(link, of: element) }
    func windows(pid: Int32) throws(AXCallFailure) -> [AXElement] { step("windows"); return try app.windows(pid: pid) }
    func focusedWindow(pid: Int32) throws(AXCallFailure) -> AXElement? { step("focusedWindow"); return try app.focusedWindow(pid: pid) }
    func mainWindow(pid: Int32) throws(AXCallFailure) -> AXElement? { step("mainWindow"); return try app.mainWindow(pid: pid) }
    func focusedElement(pid: Int32) throws(AXCallFailure) -> AXElement? { step("focusedElement"); return try app.focusedElement(pid: pid) }
    func element(at point: CGPoint, pid: Int32) throws(AXCallFailure) -> AXElement? { step("elementAt"); return try app.element(at: point, pid: pid) }
    func selectedRows(of list: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement] { step("selectedRows"); return try app.selectedRows(of: list, limit: limit) }
    func isModal(_ window: AXElement) throws(AXCallFailure) -> Bool { step("isModal"); return try app.isModal(window) }
    func isFrontmost(pid: Int32) throws(AXCallFailure) -> Bool { step("isFrontmost"); return try app.isFrontmost(pid: pid) }
    func press(_ element: AXElement) throws(AXCallFailure) { step("act"); try app.press(element) }
    func set(_ attribute: AXSettable, to content: AXContent, of element: AXElement) throws(AXCallFailure) {
        step("act")
        try app.set(attribute, to: content, of: element)
    }
    func observeChanges(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws(AXCallFailure) -> any Sendable {
        try app.observeChanges(pid: pid, onChange)
    }
    func isListed(_ window: WindowRef) -> Bool { app.isListed(window) }
    func isWaitingToBeShown(_ window: WindowRef) -> Bool { app.isWaitingToBeShown(window) }
    func isUnselectedTab(_ window: WindowRef) async -> Bool { await app.isUnselectedTab(window) }
    func match(_ window: WindowRef) throws -> WindowMatch<AXWindow> { step("match"); return try app.match(window) }
}

/// One change before every single call between the authorization and the action, for each kind of action.
@Suite struct SweepTests {
    enum Action: CaseIterable { case press, pressWithin, clickField, insertAtCaret, insertAtEnd, select, scroll }
    enum Change: CaseIterable { case personEntersWindow, personActivatesApp, otherMain, newLabel, newValue, reusedRow, replaced }

    private static let target: Int32 = 11

    private func setUp(_ action: Action, _ change: Change) async throws -> (Harness, SteppedCalls, Intent) {
        let app = FakeApp()
        let calls = SteppedCalls(app)
        let harness = Harness(app: app, calls: calls, windows: calls)
        app.add(10, "AXRow") { $0.settable = [.selected] }
        app.add(12, "AXStaticText", value: .text("Alice"), to: 10)
        app.add(50, "AXRow")
        app.add(51, "AXStaticText", value: .text("Carol"), to: 50)
        app.add(30, "AXGroup", label: "Status")
        for id in Int32(31)...40 { app.add(id, "AXStaticText", value: .text("line \(id)"), to: 30) }
        // The person types in another window of the app, where only what sends no command is pressed.
        if change == .personEntersWindow { harness.putPersonIntoTheSameApp() }
        let pressed = change == .personEntersWindow ? "AXDisclosureTriangle" : "AXButton"
        let intent: Intent
        switch action {
        case .press:
            app.add(Self.target, pressed, label: "Save", to: 10) { $0.canPress = true }
            intent = .click(.element(try await harness.ref("Save")))
        case .pressWithin:
            app.add(Self.target, pressed, label: "Save", to: 10) { $0.canPress = true }
            let status = try await harness.ref("Status")
            intent = .click(.element(try await harness.ref("Save")), expect: Condition(.textPresent, text: "done", within: status))
        case .clickField:
            app.add(Self.target, "AXTextField", label: "Note", value: .text("a.txt"), to: 10) { $0.canPress = true }
            intent = .click(.element(try await harness.ref("Note")))
        case .insertAtCaret, .insertAtEnd:
            app.add(Self.target, "AXTextField", label: "Note", value: .text("abc"), to: 10) { field in
                field.settable = [.value, .selectedText]
                field.selection = action == .insertAtCaret ? NSRange(location: 1, length: 0) : nil
            }
            intent = .typeText("X", into: .element(try await harness.ref("Note")))
        case .select:
            app.add(Self.target, "AXCell", label: "Inbox", to: 10)
            intent = .click(.element(try await harness.ref("Inbox")))
        case .scroll:
            app.add(60, "AXScrollArea") { area in
                area.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 100)
                area.links = [.verticalScrollBar: 62]
            }
            app.add(Self.target, "AXTextArea", label: "Page", to: 60) {
                $0.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 1100)
            }
            app.add(62, "AXScrollBar", value: .number(0), to: 60) { $0.settable = [.value] }
            intent = .scroll(.element(try await harness.ref("Page")), dx: 0, dy: 100)
        }
        return (harness, calls, intent)
    }

    private static func apply(_ change: Change, to state: inout FakeApp.State) {
        switch change {
        case .personEntersWindow: state.focused = FakeApp.root
        case .personActivatesApp: state.isFrontmost = true
        case .otherMain: state.main = FakeApp.humanWindow
        case .newLabel: state.change(target) { $0.attributes.label = "Delete" }
        case .newValue: state.change(target) { $0.value = .text("b.txt") }
        case .reusedRow: state.change(12) { $0.value = .text("Bob") }
        case .replaced: state.replace(target, with: 99)
        }
    }

    /// The names of the calls before which the change went unnoticed.
    private func unnoticed(_ action: Action, _ change: Change) async throws -> [String] {
        var unnoticed: [String] = []
        var index = 0
        while true {
            let (harness, calls, intent) = try await setUp(action, change)
            let app = harness.app
            let position = index
            harness.validity.during(1) { calls.arm(before: position) { app.change { Self.apply(change, to: &$0) } } }
            _ = try await harness.perform(intent)
            let names = calls.names
            guard index < names.count else { return unnoticed }
            if !app.pressed.isEmpty || !app.sets.isEmpty { unnoticed.append(names[index]) }
            index += 1
        }
    }

    @Test(arguments: Action.allCases, [Change.personEntersWindow, .personActivatesApp])
    func aPersonWhoArrivesIsNoticedUpToTheCallItself(action: Action, change: Change) async throws {
        // A press on a field may send a command, so it does not begin while the person is in the app.
        let isRefused = action == .clickField && change == .personEntersWindow
        #expect(try await unnoticed(action, change) == (isRefused ? [] : ["act"]))
    }

    /// The app makes another window its main one, to which it then sends the command of a button.
    @Test func anotherMainWindowIsNoticedUntilItsLastRead() async throws {
        let late = try await unnoticed(.press, .otherMain)
        #expect(late.last == "act")
        #expect(late.allSatisfy { ["isFrontmost", "link", "act"].contains($0) }, "\(late)")
    }

    /// Only the value of the target and the questions about the person come after its last check.
    @Test(arguments: Action.allCases, [Change.newLabel, .replaced])
    func anotherTargetIsNoticedUntilThePersonIsCheckedAtLast(action: Action, change: Change) async throws {
        let late = try await unnoticed(action, change)
        // The call to a target that is gone fails. A selection calls the row, and scrolling the scroll bar.
        let callsTarget = action != .select && action != .scroll
        #expect(late.contains("act") == (change == .newLabel || !callsTarget))
        #expect(late.allSatisfy { ["value", "isFrontmost", "focusedWindow", "mainWindow", "link", "act"].contains($0) }, "\(late)")
        #expect(late.count <= 8)
    }

    /// The field that is clicked shows another item before a call of the last look.
    @Test func anotherValueInAClickedFieldIsNoticedUntilItsLastRead() async throws {
        let late = try await unnoticed(.clickField, .newValue)
        #expect(late.last == "act")
        #expect(late.allSatisfy { ["isFrontmost", "focusedWindow", "mainWindow", "link", "act"].contains($0) }, "\(late)")
    }

    @Test(arguments: Action.allCases.filter { $0 != .scroll })
    func aReusedRowIsNoticedUntilTheTargetIsCheckedAtLast(action: Action) async throws {
        let late = try await unnoticed(action, .reusedRow)
        #expect(late.last == "act")
        #expect(late.count <= 12, "\(late)")
        #expect(!late.contains("canPress") && !late.contains("canSet") && !late.contains("match"), "\(late)")
    }
}
