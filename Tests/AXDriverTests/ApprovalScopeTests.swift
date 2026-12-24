import SeatCore
import Testing
@testable import AXDriver
@testable import SystemKit

/// Adds elements with names, so that events can speak of them.
private final class Desk {
    let app: FakeApp
    private var next: Int32 = 10
    private(set) var ids: [String: Int32] = ["window": FakeApp.root]
    init(_ app: FakeApp) { self.app = app }

    @discardableResult
    func add(_ role: String, _ key: String? = nil, label: String? = nil, text: String? = nil, number: Double? = nil, to parent: String = "window", selected: Bool? = nil) -> String {
        next += 1
        let key = key ?? "#\(next)"
        ids[key] = next
        app.add(next, role, label: label, value: text.map { .text($0) } ?? number.map { .number($0) }, to: ids[parent]!) { e in
            e.attributes.isSelected = selected
            if ["AXButton", "AXCheckBox", "AXRadioButton"].contains(role) { e.canPress = true }
        }
        return key
    }
    func text(_ key: String, _ text: String) { let id = ids[key]!; app.change { $0.change(id) { $0.value = .text(text) } } }
    func number(_ key: String, _ n: Double) { let id = ids[key]!; app.change { $0.change(id) { $0.value = .number(n) } } }
    func label(_ key: String, _ l: String) { let id = ids[key]!; app.change { $0.change(id) { $0.attributes.label = l } } }
    func select(_ old: String, _ new: String) {
        let (a, b) = (ids[old]!, ids[new]!)
        app.change { $0.change(a) { $0.attributes.isSelected = false }; $0.change(b) { $0.attributes.isSelected = true } }
    }
    func first(_ key: String, of parent: String) {
        let (k, p) = (ids[key]!, ids[parent]!)
        app.change { $0.change(p) { $0.children.removeAll { $0 == k }; $0.children.insert(k, at: 0) } }
    }
    func row(_ key: String, _ texts: [String], to table: String, selected: Bool = false) {
        add("AXRow", key, to: table, selected: selected)
        for (i, t) in texts.enumerated() { add("AXStaticText", "\(key).\(i)", text: t, to: key) }
    }
}

/// Something that changes while the person decides. When it is `right`, the approval should survive it.
private struct Event {
    let name: String
    let right: Bool
    let run: (Desk) -> Void

    init(_ name: String, right: Bool, _ run: @escaping (Desk) -> Void) { (self.name, self.right, self.run) = (name, right, run) }
}

private struct Kind {
    let name: String
    let target: String
    let build: (Desk) -> Void
    let events: [Event]
}

/// Models of windows, not measured ones.
private enum Windows {
    static func split(_ d: Desk) {
        d.add("AXSplitGroup", "split")
        d.add("AXScrollArea", "left", to: "split"); d.add("AXSplitter", to: "split")
        d.add("AXScrollArea", "middle", to: "split"); d.add("AXSplitter", to: "split")
        d.add("AXGroup", "right", to: "split")
    }
    static func toolbar(_ d: Desk, _ names: [String]) { d.add("AXToolbar", "bar"); for n in names { d.add("AXButton", n, label: n, to: "bar") } }

    static func mail(_ d: Desk, rows: Int = 8) {
        d.label("window", "Inbox")
        toolbar(d, ["Delete", "Reply", "Archive"]); split(d)
        d.add("AXOutline", "folders", to: "left")
        d.row("inbox", ["Inbox", "12"], to: "folders", selected: true); d.row("sent", ["Sent", ""], to: "folders")
        d.add("AXTable", "list", to: "middle")
        for i in 0..<rows { d.row("m\(i)", ["Sender \(i)", "Subject \(i)", "\(i + 1) December"], to: "list", selected: i == 0) }
        d.add("AXStaticText", "from", text: "Sender 0", to: "right"); d.add("AXStaticText", "subject", text: "Subject 0", to: "right")
        d.add("AXTextArea", "body", text: "Body of message 0", to: "right"); d.add("AXButton", "Unsubscribe", label: "Unsubscribe", to: "right")
        d.add("AXStaticText", "status", text: "12 unread")
    }
    static func chat(_ d: Desk) {
        d.label("window", "Chat")
        toolbar(d, ["Delete chat"]); split(d)
        d.add("AXTable", "people", to: "left")
        d.row("alice", ["Alice", "See you"], to: "people", selected: true); d.row("bob", ["Bob", "Thanks"], to: "people")
        d.add("AXStaticText", "header", text: "Alice", to: "right")
        d.add("AXScrollArea", "scroll", to: "right"); d.add("AXList", "messages", to: "scroll")
        for i in 0..<10 { d.add("AXStaticText", "msg\(i)", text: "Message \(i)", to: "messages") }
        d.add("AXTextArea", "composer", label: "Message", text: "Hello", to: "right"); d.add("AXButton", "Send", label: "Send", to: "right")
    }
    static func editor(_ d: Desk) {
        d.label("window", "Report.txt")
        toolbar(d, ["Save", "Share"])
        d.add("AXScrollArea", "area"); d.add("AXTextArea", "page", text: "The report", to: "area")
        d.add("AXStaticText", "words", text: "1,234 words"); d.add("AXStaticText", "sync", text: "Edited")
    }
    static func downloads(_ d: Desk) {
        d.label("window", "Downloads")
        toolbar(d, ["Clear list"])
        d.add("AXTable", "list")
        for i in 0..<3 { d.row("f\(i)", ["File \(i).zip", "41 of 90 MB"], to: "list"); d.add("AXButton", "stop\(i)", label: "Cancel \(i)", to: "f\(i)") }
        d.add("AXStaticText", "total", text: "3 downloads, 12 MB/s")
    }
    static func settings(_ d: Desk) {
        d.label("window", "Accounts")
        split(d)
        d.add("AXOutline", "pages", to: "left"); d.row("accounts", ["Accounts"], to: "pages", selected: true); d.row("storage", ["Storage"], to: "pages")
        d.add("AXStaticText", "heading", text: "Accounts", to: "right"); d.add("AXStaticText", "who", text: "Personal", to: "right")
        d.add("AXStaticText", "a", text: "Mail and contacts", to: "right"); d.add("AXPopUpButton", "account", text: "Personal", to: "right")
        d.add("AXButton", "Delete account", label: "Delete account", to: "right"); d.add("AXCheckBox", "keep", label: "Keep a copy", number: 1, to: "right")
        d.add("AXStaticText", "b", text: "Two devices", to: "right"); d.add("AXStaticText", "c", text: "Since 2020", to: "right")
        d.add("AXStaticText", "free", text: "Calculating", to: "right")
    }
    static func sheet(_ d: Desk) {
        downloads(d)
        d.add("AXSheet", "sheet"); d.add("AXStaticText", "question", text: "Delete the account of Alice", to: "sheet")
        for i in 0..<4 { d.add("AXStaticText", "line\(i)", text: "Line \(i)", to: "sheet") }
        d.add("AXPopUpButton", "pop", text: "Personal", to: "sheet"); d.add("AXCheckBox", "check", label: "Also delete the files", number: 0, to: "sheet")
        d.add("AXTextField", "field", label: "Reason", text: "Old", to: "sheet")
        d.add("AXGroup", "buttons", to: "sheet"); d.add("AXStaticText", "step", text: "Step", to: "buttons"); d.add("AXButton", "Erase", label: "Erase", to: "buttons")
    }
    static func webmail(_ d: Desk) {
        d.label("window", "(3) Inbox")
        d.add("AXWebArea", "page", label: "(3) Inbox")
        d.add("AXGroup", "nav", to: "page"); d.add("AXStaticText", "count", text: "Inbox 3", to: "nav")
        d.add("AXTable", "list", to: "page"); for i in 0..<6 { d.row("m\(i)", ["Sender \(i)", "Subject \(i)"], to: "list") }
        d.add("AXHeading", "subject", label: "Subject 0", to: "page"); d.add("AXStaticText", "from", text: "Sender 0", to: "page")
        d.add("AXStaticText", "body", text: "Body 0", to: "page"); for i in 0..<3 { d.add("AXStaticText", text: "Quote \(i)", to: "page") }
        d.add("AXButton", "Delete", label: "Delete", to: "page"); for i in 0..<3 { d.add("AXStaticText", text: "Footer \(i)", to: "page") }
    }

    static func wizard(_ d: Desk) {
        d.label("window", "Assistant"); d.add("AXStaticText", "question", text: "Erase the disk Alice")
        for i in 0..<5 { d.add("AXStaticText", text: "Step \(i)") }; d.add("AXButton", "Erase", label: "Erase")
    }
    static func webchat(_ d: Desk) {
        d.label("window", "Chat"); d.add("AXWebArea", "page", label: "Chat"); d.add("AXGroup", "nav", to: "page"); d.add("AXStaticText", "count", text: "Unread 3", to: "nav")
        d.add("AXHeading", "header", label: "Alice", to: "page"); d.add("AXList", "messages", to: "page")
        for i in 0..<10 { d.add("AXStaticText", "msg\(i)", text: "Message \(i)", to: "messages") }
        d.add("AXGroup", "foot", to: "page"); d.add("AXStaticText", text: "Enter sends", to: "foot"); d.add("AXStaticText", text: "Bold", to: "foot"); d.add("AXStaticText", text: "Files", to: "foot"); d.add("AXButton", "Send", label: "Send", to: "foot")
    }
    static func webdialog(_ d: Desk) {
        webmail(d); d.add("AXGroup", "modal", to: "page"); d.add("AXStaticText", "question", text: "Close the account of Alice", to: "modal")
        for i in 0..<5 { d.add("AXStaticText", text: "Term \(i)", to: "modal") }; d.add("AXButton", "Close account", label: "Close account", to: "modal")
    }
    static var newMail: Event { Event("a mail comes in", right: true) { d in d.row("new", ["Sender 99", "Subject 99", "today"], to: "list"); d.first("new", of: "list") } }
    static var kinds: [Kind] { [
        Kind(name: "mail, Delete in the toolbar", target: "Delete", build: { mail($0) }, events: [
            newMail,
            Event("unread in the sidebar 12 to 13", right: true) { $0.text("inbox.1", "13") },
            Event("status 12 to 13 unread", right: true) { $0.text("status", "13 unread") },
            Event("status 'Downloading 3 of 7'", right: true) { $0.text("status", "Downloading 3 of 7") },
            Event("another mail is selected, with its preview", right: false) { d in d.select("m0", "m3"); d.text("from", "Sender 3"); d.text("subject", "Subject 3"); d.text("body", "Body of message 3") },
            Event("another mail is selected, no preview", right: false) { $0.select("m0", "m3") },
        ]),
        Kind(name: "mail, Unsubscribe in the message", target: "Unsubscribe", build: { mail($0) }, events: [
            newMail, Event("status 12 to 13 unread", right: true) { $0.text("status", "13 unread") },
            Event("another mail is shown", right: false) { d in d.select("m0", "m3"); d.text("from", "Sender 3"); d.text("subject", "Subject 3"); d.text("body", "Body of message 3") },
        ]),
        Kind(name: "chat, Send", target: "Send", build: chat, events: [
            Event("a message comes in here", right: true) { $0.add("AXStaticText", "in", text: "Are you there", to: "messages") },
            Event("a message comes in elsewhere", right: true) { $0.text("bob.1", "New words") },
            Event("'is typing' appears", right: true) { $0.add("AXStaticText", "typing", text: "Alice is typing", to: "scroll") },
            Event("another conversation is opened", right: false) { d in d.select("alice", "bob"); d.text("header", "Bob"); for i in 0..<10 { d.text("msg\(i)", "Other \(i)") } },
        ]),
        Kind(name: "chat, Delete chat in the toolbar", target: "Delete chat", build: chat, events: [
            Event("a message comes in here", right: true) { $0.add("AXStaticText", "in", text: "Are you there", to: "messages") },
            Event("a message comes in elsewhere", right: true) { $0.text("bob.1", "New words") },
            Event("another conversation is opened", right: false) { d in d.select("alice", "bob"); d.text("header", "Bob"); for i in 0..<10 { d.text("msg\(i)", "Other \(i)") } },
        ]),
        Kind(name: "editor, Save in the toolbar", target: "Save", build: editor, events: [
            Event("the word count catches up", right: true) { $0.text("words", "1,240 words") },
            Event("'Edited' becomes 'Saved'", right: true) { $0.text("sync", "Saved") },
            Event("another document in the window", right: false) { d in d.label("window", "Letter.txt"); d.text("page", "The letter") },
        ]),
        Kind(name: "downloads, Clear list in the toolbar", target: "Clear list", build: downloads, events: [
            Event("41 to 42 of 90 MB", right: true) { $0.text("f1.1", "42 of 90 MB") },
            Event("12 to 13 MB/s", right: true) { $0.text("total", "3 downloads, 13 MB/s") },
        ]),
        Kind(name: "downloads, Cancel in a row", target: "Cancel 1", build: downloads, events: [
            Event("another row goes on", right: true) { $0.text("f2.1", "42 of 90 MB") },
            Event("its own row goes on", right: true) { $0.text("f1.1", "42 of 90 MB") },
            Event("the row shows another file", right: false) { $0.text("f1.0", "Other.zip") },
        ]),
        Kind(name: "settings, Delete account", target: "Delete account", build: settings, events: [
            Event("'Calculating' becomes '41 GB free'", right: true) { $0.text("free", "41 GB free") },
            Event("another page is shown", right: false) { d in d.select("accounts", "storage"); d.text("heading", "Storage"); d.text("who", "Disk") },
            Event("another account in the pop-up only", right: false) { $0.text("account", "Business") },
        ]),
        Kind(name: "sheet, Erase", target: "Erase", build: sheet, events: [
            Event("the window behind it goes on", right: true) { $0.text("f1.1", "42 of 90 MB") },
            Event("the question names somebody else", right: false) { $0.text("question", "Delete the account of Bob") },
            Event("a field in it changes", right: false) { $0.text("field", "New") },
            Event("its pop-up says Business", right: false) { $0.text("pop", "Business") },
            Event("its check box is set", right: false) { $0.number("check", 1) },
        ]),
        Kind(name: "plain window, Erase", target: "Erase", build: wizard, events: [Event("the question names another disk", right: false) { $0.text("question", "Erase the disk Bob") }]),
        Kind(name: "web chat, Send", target: "Send", build: webchat, events: [
            Event("a message comes in here", right: true) { $0.add("AXStaticText", "in", text: "Are you there", to: "messages") },
            Event("unread 3 to 4", right: true) { $0.text("count", "Unread 4") },
            Event("another conversation is opened, title the same", right: false) { d in d.label("header", "Bob"); for i in 0..<10 { d.text("msg\(i)", "Other \(i)") } },
        ]),
        Kind(name: "web mail, a question over the page", target: "Close account", build: webdialog, events: [
            newMail, Event("the question names somebody else", right: false) { $0.text("question", "Close the account of Bob") },
        ]),
        Kind(name: "web mail, Delete", target: "Delete", build: webmail, events: [
            newMail,
            Event("title and counter 3 to 4", right: true) { d in d.label("window", "(4) Inbox"); d.label("page", "(4) Inbox"); d.text("count", "Inbox 4") },
            Event("another mail is shown", right: false) { d in d.label("subject", "Subject 3"); d.text("from", "Sender 3"); d.text("body", "Body 3"); d.label("window", "Subject 3"); d.label("page", "Subject 3") },
        ]),
    ] }
}


/// What an approval, or a word that saves, survives. The two numbers are decided: a wider comparison ends right
/// approvals, and a narrower one lets presses through that are for something else.
@Suite struct ApprovalScopeTests {
    private static let endedAlthoughRight: Set = [
        "downloads, Cancel in a row: its own row goes on", "web chat, Send: unread 3 to 4", "web mail, Delete: title and counter 3 to 4",
    ]

    private func rated(_ kind: Kind) async throws -> (harness: Harness, desk: Desk, ref: ElementRef, signals: TargetSignals) {
        let harness = Harness(), desk = Desk(harness.app)
        kind.build(desk)
        let id = desk.app.change { state in state.elements.first { $0.value.attributes.label == kind.target }!.key }
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(id), in: FakeApp.leased))
        return (harness, desk, ref, try await harness.signals(ref))
    }

    private func count(_ isEnded: (Kind, Event) async throws -> Bool) async throws {
        var ended: [Bool: Set<String>] = [true: [], false: []], tried = [true: 0, false: 0]
        for kind in Windows.kinds {
            for event in kind.events {
                tried[event.right]! += 1
                if try await isEnded(kind, event) { ended[event.right]!.insert("\(kind.name): \(event.name)") }
            }
        }
        #expect(tried == [true: 24, false: 17])
        #expect(ended[true] == Self.endedAlthoughRight)
        #expect(ended[false]!.count == 17)
    }

    @Test func threeOf24RightApprovalsEndAndNoneOf17WrongPressesGoesOut() async throws {
        try await count { kind, event in
            let (harness, desk, ref, _) = try await rated(kind)
            event.run(desk)
            let error = try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error
            #expect(harness.app.pressed.isEmpty == (error != nil))
            return error != nil
        }
    }

    /// The change comes while the prompt is open, and the target is rated again before the action.
    @Test func theEngineDecidesTheSameAfterThePrompt() async throws {
        try await count { kind, event in
            let (harness, desk, ref, before) = try await rated(kind)
            event.run(desk)
            guard let after = try? await harness.signals(ref) else { return true }
            return after.identity != before.identity || !after.surroundings.stillShows(before.surroundings)
        }
    }

    // MARK: - What must be noticed in a dialog and in a window

    private typealias Change = @Sendable (inout FakeApp.State, [String: Int32]) -> Void

    private static func value(_ key: String, _ value: AXContent) -> Change { { state, ids in state.change(ids[key]!) { $0.value = value } } }

    /// A sheet with a question, five nearer texts beside the button, and something else in it.
    private static func sheet(_ desk: Desk, _ add: (Desk) -> Void) {
        desk.add("AXSheet", "sheet")
        desk.add("AXStaticText", "question", text: "Alice", to: "sheet")
        desk.add("AXGroup", "group", to: "sheet")
        for index in 0..<5 { desk.add("AXStaticText", text: "Near \(index)", to: "group") }
        add(desk)
        desk.add("AXButton", "target", label: "Save", to: "group")
    }

    private static let changes: [(name: String, build: @Sendable (Desk) -> Void, change: Change)] = [
        ("a pop-up", { sheet($0) { $0.add("AXPopUpButton", "it", label: "Visible to", text: "Only me", to: "sheet") } }, value("it", .text("Everyone"))),
        ("a check box", { sheet($0) { $0.add("AXCheckBox", "it", label: "Delete the originals", number: 0, to: "sheet") } }, value("it", .number(1))),
        ("a switch", { sheet($0) { $0.add("AXSwitch", "it", label: "Share", number: 0, to: "sheet") } }, value("it", .number(1))),
        ("a slider", { sheet($0) { $0.add("AXSlider", "it", label: "Amount", number: 1, to: "sheet") } }, value("it", .number(9))),
        ("a stepper", { sheet($0) { $0.add("AXIncrementor", "it", label: "Copies", number: 1, to: "sheet") } }, value("it", .number(9))),
        ("the text of a check box", { sheet($0) { $0.add("AXCheckBox", "it", label: "Send to Alice", number: 1, to: "sheet") } },
         { state, ids in state.change(ids["it"]!) { $0.attributes.label = "Send to everyone" } }),
        ("another radio button", { sheet($0) { desk in
            desk.add("AXRadioButton", "it", label: "Only me", number: 1, to: "sheet")
            desk.add("AXRadioButton", "other", label: "Everyone", number: 0, to: "sheet")
        } }, { state, ids in
            state.change(ids["it"]!) { $0.value = .number(0) }
            state.change(ids["other"]!) { $0.value = .number(1) }
        }),
        ("the question, with two links beside the button", { sheet($0) { desk in
            for name in ["Help", "Terms"] { desk.add("AXLink", label: name, to: "group") }
        } }, value("question", .text("Bob"))),
        ("the question, with two unnamed buttons beside the button", { sheet($0) { desk in
            for _ in 0..<2 { desk.add("AXButton", to: "group") }
        } }, value("question", .text("Bob"))),
        ("the title of the window", { desk in
            desk.add("AXSplitGroup", "split")
            desk.add("AXGroup", "left", to: "split")
            desk.add("AXGroup", "right", to: "split")
            for index in 0..<4 { desk.add("AXStaticText", text: "Near \(index)", to: "right") }
            desk.add("AXButton", "target", label: "Save", to: "right")
        }, { state, _ in state.change(FakeApp.root) { $0.attributes.label = "Bob" } }),
        ("the selected row", { desk in
            desk.add("AXTable", "table")
            desk.row("alice", ["Alice"], to: "table", selected: true)
            desk.row("bob", ["Bob"], to: "table")
            desk.add("AXToolbar", "bar")
            desk.add("AXButton", "target", label: "Save", to: "bar")
        }, { state, ids in
            state.change(ids["alice"]!) { $0.attributes.isSelected = false }
            state.change(ids["bob"]!) { $0.attributes.isSelected = true }
        }),
    ]

    @Test(arguments: changes.indices, [false, true]) func aChangeOfWhatIsSetOrAskedEndsIt(index: Int, isLate: Bool) async throws {
        let (name, build, change) = Self.changes[index]
        let harness = Harness(), app = harness.app, desk = Desk(app)
        build(desk)
        let ids = desk.ids, ref = try await harness.ref("Save")
        _ = try await harness.signals(ref)
        if isLate { harness.validity.during(1) { app.change { change(&$0, ids) } } } else { app.change { change(&$0, ids) } }
        let error = try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error
        #expect(error == .notDispatched(.surroundingsChanged), "\(name)")
        #expect(app.pressed.isEmpty, "\(name)")
    }

    // MARK: - Long lists and pages

    /// The list says which rows are selected, also behind the first 300 that are read.
    @Test func aListWithMoreRowsThanAreReadIsNoReasonToRefuse() async throws {
        let harness = Harness(), app = harness.app, desk = Desk(app)
        Windows.mail(desk, rows: 400)
        desk.select("m0", "m390")
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(desk.ids["Delete"]!), in: FakeApp.leased))
        #expect(try await harness.signals(ref).surroundings.texts != nil)
        #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == nil)
        desk.select("m390", "m391")
        #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.count == 1)
    }

    /// Nobody can say whether a text is gone from what was not read, so nobody is asked.
    @Test func moreSelectedRowsOrAPageThatIsNotReadWholeAreUnknown() async throws {
        let mail = Harness(), many = Desk(mail.app)
        Windows.mail(many, rows: 60)
        mail.app.change { state in for index in 0..<51 { state.change(many.ids["m\(index)"]!) { $0.attributes.isSelected = true } } }
        let page = Harness(limits: WindowTree.Limits(elements: 1500, depth: 64, childrenPerElement: 9)), long = Desk(page.app)
        Windows.webchat(long)
        for (harness, desk, name) in [(mail, many, "Delete"), (page, long, "Send")] {
            _ = try await harness.observe()
            let ref = try #require(harness.driver.references.reference(to: FakeApp.element(desk.ids[name]!), in: FakeApp.leased))
            #expect(try await harness.signals(ref).surroundings.texts == nil)
            #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == .notDispatched(.surroundingsChanged))
            #expect(harness.app.pressed.isEmpty)
        }
    }
}
