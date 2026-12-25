import CoreGraphics
import Foundation
import SeatCore
import Testing
@testable import AXDriver

@Suite struct TargetSignalsTests {
    let harness = Harness()
    var app: FakeApp { harness.app }
    private let point = Target.point(WindowPoint(x: 15, y: 25))

    private func isUnknown(_ target: Target?) async throws -> Bool {
        do {
            _ = try await harness.signals(for: target)
            return false
        } catch AXPerceptionError.staleElement {
            return true
        }
    }

    private func signalsError(_ ref: ElementRef) async throws -> AXPerceptionError? {
        do {
            _ = try await harness.signals(ref)
            return nil
        } catch let error as AXPerceptionError {
            return error
        }
    }

    @Test func signalsDescribeWhatTheClassifierNeeds() async throws {
        app.add(10, "AXGroup")
        app.add(11, "AXTextField", value: .text("me"), to: 10)
        app.addButton(12, "결제", to: 10)
        app.addButton(13, nil)
        app.addSecureField(14, "secret")
        app.change { $0.elements[FakeApp.root]!.links[.defaultButton] = 12 }
        let refs = try await harness.observe().elements
        let pay = try await harness.signals(#require(refs.first { $0.label == "결제" }).ref)
        #expect(pay.role == "AXButton")
        #expect(pay.label == "결제")
        #expect(pay.isDefaultButton)
        #expect(pay.isInForm)
        let icon = try await harness.signals(#require(refs.first { $0.role == "AXButton" && $0.label == nil }).ref)
        #expect(icon.label == nil)
        #expect(!icon.isDefaultButton)
        #expect(icon.identity != pay.identity)
        let password = try await harness.signals(#require(refs.first { $0.label == "Password" }).ref)
        #expect(password.isSecure)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func theIdentityStaysUntilTheTargetChanges() async throws {
        app.addButton(10, "저장")
        let ref = try await harness.ref("저장")
        let first = try await harness.signals(ref)
        app.addButton(11, "Other")
        _ = try await harness.observe()
        #expect(try await harness.signals(ref) == first)
        app.change { state in state.change(10) { $0.attributes.label = "삭제" } }
        #expect(try await signalsError(ref) == .staleElement)
        let renamed = try await harness.ref("삭제")
        #expect(try await harness.signals(renamed).identity != first.identity)
    }

    @Test func aMarkedFormCountsAsAForm() async throws {
        app.add(10, "AXGroup") { $0.attributes.subrole = "AXLandmarkForm" }
        app.add(11, "AXGroup", to: 10)
        app.addButton(12, "Go", to: 11)
        app.addButton(13, "Elsewhere")
        #expect(try await harness.signals(harness.ref("Go")).isInForm)
        #expect(try await !harness.signals(harness.ref("Elsewhere")).isInForm)
    }

    @Test func aPointOnTheTextOfAButtonMeansTheButton() async throws {
        app.addButton(10, "Remove")
        app.add(11, "AXStaticText", value: .text("삭제"), to: 10)
        app.change { $0.hit = 11 }
        let ref = try await harness.ref("Remove")
        let found = try await harness.signals(for: point)
        #expect(found.identity == ref.token)
        #expect(found.role == "AXButton")
        #expect(found.visibleText == "삭제")
        #expect(app.change { $0.askedPoint } == CGPoint(x: FakeApp.origin.x + 15, y: FakeApp.origin.y + 25))
    }

    @Test func aPointInAFieldMeansTheFieldWhateverIsAroundIt() async throws {
        app.addButton(10, "Row")
        app.add(11, "AXTextField", label: "Name", value: .text("typed"), to: 10)
        app.change { $0.hit = 11 }
        let ref = try await harness.ref("Name")
        let found = try await harness.signals(for: point)
        #expect(found.identity == ref.token)
        #expect(found.visibleText == "")
    }

    @Test func aPointIsUnknownUnlessTheObservedElementIsStillThere() async throws {
        app.addButton(10, "저장")
        app.change { $0.hit = 10 }
        #expect(try await isUnknown(point))
        _ = try await harness.observe()
        #expect(try await !isUnknown(point))
        app.change { state in state.change(10) { $0.attributes.label = "삭제" } }
        #expect(try await isUnknown(point))
        _ = try await harness.observe()
        app.change { $0.hit = FakeApp.humanWindow }
        #expect(try await isUnknown(point))
        app.change { $0.hit = nil }
        #expect(try await isUnknown(point))
    }

    @Test func theFocusCountsOnlyInTheLeasedWindow() async throws {
        app.addField(10, "text", caret: nil)
        let ref = try await harness.ref("text")
        #expect(try await isUnknown(nil))
        app.change { $0.focusedElement = FakeApp.humanWindow }
        #expect(try await isUnknown(nil))
        app.change { $0.focusedElement = 10 }
        #expect(try await harness.signals(for: nil).identity == ref.token)
    }

    @Test func theDefaultButtonOfASheetComesBeforeTheOneOfItsWindow() async throws {
        app.addButton(10, "Save")
        app.add(20, "AXSheet") { $0.links[.defaultButton] = 21 }
        app.addButton(21, "Delete", to: 20)
        app.add(22, "AXTextField", label: "Name", to: 20)
        app.change { $0.elements[FakeApp.root]!.links[.defaultButton] = 10 }
        let inSheet = try await harness.signals(harness.ref("Name"))
        #expect(inSheet.defaultButtonLabel == "Delete")
        #expect(!inSheet.isDefaultButton)
        #expect(try await harness.signals(harness.ref("Delete")).isDefaultButton)
        #expect(try await harness.signals(harness.ref("Save")).isDefaultButton)
    }

    /// Return presses it, whatever its name for assistive software is.
    @Test func theDefaultButtonIsNamedByWhatItShows() async throws {
        app.add(20, "AXTextField", label: "Name")
        app.addButton(10, "Search")
        app.change { $0.elements[FakeApp.root]!.links[.defaultButton] = 10 }
        func name() async throws -> String? { try await harness.signals(harness.ref("Name")).defaultButtonLabel }
        #expect(try await name() == "Search")
        app.add(11, "AXStaticText", value: .text("Search"), to: 10)
        #expect(try await name() == "Search")
        app.change { state in state.change(11) { $0.value = .text("Delete account") } }
        #expect(try await name() == "Delete account / Search")
        app.change { state in state.change(10) { $0.attributes.label = nil } }
        #expect(try await name() == "Delete account")
        // Behind more parts than are read.
        app.change { state in state.change(10) { ($0.attributes.label, $0.children) = ("Search", []) } }
        for id in Int32(100)..<160 { app.add(id, "AXImage", to: 10) }
        app.change { state in state.change(10) { $0.children.append(11) } }
        #expect(try await name() == nil)
    }

    @Test func aPasswordIsLookedForInTheFormOrElseInTheWindow() async throws {
        app.add(10, "AXGroup") { $0.attributes.subrole = "AXLandmarkForm" }
        app.addButton(11, "Search", to: 10)
        app.addButton(12, "Elsewhere")
        #expect(try await harness.signals(harness.ref("Elsewhere")).asksPassword == false)
        app.addSecureField(13, "secret")
        #expect(try await harness.signals(harness.ref("Elsewhere")).asksPassword == true)
        #expect(try await harness.signals(harness.ref("Search")).asksPassword == false)
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func whatWasNotReadCompletelyIsUnknown() async throws {
        let harness = Harness(limits: WindowTree.Limits(elements: 2, depth: 64, childrenPerElement: 10))
        harness.app.addButton(10, "Go")
        harness.app.addSecureField(11, "secret")
        let found = try await harness.signals(harness.ref("Go"))
        #expect(found.asksPassword == nil)
    }

    /// No text is something else than a text that was not reached.
    @Test func aTextThatWasNotReadIsNotTakenForNone() async throws {
        app.addButton(10, "Search")
        app.add(11, "AXImage", to: 10)
        #expect(try await harness.signals(harness.ref("Search")).visibleText == "")
        app.add(12, "AXStaticText", value: .text("Delete account"), to: 10)
        #expect(try await harness.signals(harness.ref("Search")).visibleText == "Delete account")
        app.change { state in state.change(10) { $0.children = [11] } }
        for id in Int32(100)..<160 { app.add(id, "AXImage", to: 10) }
        app.change { state in state.change(10) { $0.children.append(12) } }
        #expect(try await harness.signals(harness.ref("Search")).visibleText == nil)
    }

    @Test func descriptionsContainNoContent() async throws {
        app.addButton(10, "private")
        let found = try await harness.signals(harness.ref("private"))
        var dumped = ""
        dump(found, to: &dumped)
        for text in ["\(found)", String(reflecting: found), dumped] { #expect(!text.contains("private")) }
    }

    // MARK: - Inserted text

    @Test func aFieldWhoseTextCanBeSetTakesInsertedText() async throws {
        app.addField(10, "abc", caret: nil)
        app.addButton(11, "Go")
        #expect(try await harness.signals(harness.ref("AXTextArea")).takesInsertedText)
        #expect(try await !harness.signals(harness.ref("Go")).takesInsertedText)
    }

    @Test func aFieldThatCannotBeSetOrCanBePressedOrIsDisabledOrSecureTakesNone() async throws {
        app.add(10, "AXTextField", label: "fixed")
        app.add(11, "AXTextField", label: "pressable") { field in
            field.settable = [.value]
            field.canPress = true
        }
        app.add(12, "AXTextField", label: "disabled") { field in
            field.settable = [.value]
            field.attributes.isEnabled = false
        }
        app.addSecureField(13, "secret")
        for name in ["fixed", "pressable", "disabled", "Password"] {
            #expect(try await !harness.signals(harness.ref(name)).takesInsertedText)
        }
    }

    @Test func aFieldInWebContentTakesNone() async throws {
        app.add(8, "AXWebArea")
        app.add(9, "AXGroup", to: 8)
        app.add(10, "AXTextField", label: "Name", to: 9) { $0.settable = [.value] }
        #expect(try await !harness.signals(harness.ref("Name")).takesInsertedText)
    }

    @Test(arguments: [FakeApp.Call.canSet, .canPress])
    func whatIsNotKnownOfAFieldMeansThatItTakesNone(call: FakeApp.Call) async throws {
        app.addField(10, "abc", caret: nil)
        let ref = try await harness.ref("AXTextArea")
        app.change { $0.failures[call] = AXCallFailure(.failure) }
        #expect(try await !harness.signals(ref).takesInsertedText)
    }

    /// The driver has only two ways to act on an app, a press and a set. Neither is a key event.
    @Test(arguments: [nil, NSRange(location: 1, length: 0)])
    func typingSetsTheTextAndNothingElse(caret: NSRange?) async throws {
        app.addField(10, "abc", caret: caret)
        let ref = try await harness.ref("AXTextArea")
        #expect(try await harness.signals(ref).takesInsertedText)
        #expect(try await harness.perform(.typeText("X", into: .element(ref))).isVerified)
        #expect(app.change { $0.setAttributes } == [caret == nil ? .value : .selectedText])
        #expect(app.pressed.isEmpty)
    }

    // MARK: - Surroundings

    private func surroundings(of label: String = "Delete") async throws -> [String]? {
        try await harness.signals(harness.ref(label)).surroundings.texts
    }

    @Test func theTextsOfTheItemAreToldNearestFirst() async throws {
        for (id, title) in [(Int32(10), "Order 1"), (30, "Order 2")] {
            app.add(id, "AXRow")
            app.add(id + 1, "AXStaticText", value: .text(title), to: id)
            app.add(id + 2, "AXList", to: id)
            app.add(id + 3, "AXGroup", to: id + 2)
            app.add(id + 4, "AXTextField", value: .text("Apple \(id)"), to: id + 3)
            app.addButton(id + 5, "Edit", to: id + 3)
            app.addButton(id + 6, "Delete \(id)", to: id + 3)
        }
        #expect(try await surroundings(of: "Delete 10") == ["Apple 10", "Order 1"])
        #expect(try await surroundings(of: "Delete 30") == ["Apple 30", "Order 2"])
    }

    /// No item: a pane that shows one name, and a window with the name beside the button.
    @Test(arguments: [true, false])
    func withoutAnItemTheClosestTextIsTold(isInPane: Bool) async throws {
        let parent = isInPane ? Int32(9) : FakeApp.root
        if isInPane { app.add(9, "AXGroup") }
        app.add(10, "AXStaticText", value: .text("Alice"), to: parent)
        app.addButton(11, "Delete", to: parent)
        #expect(try await surroundings() == ["Alice"])
    }

    /// The person approves a transfer by its amount, so no field may push another one out.
    @Test(arguments: [("Transfer", [("To", "Kim 110-234"), ("Amount", "50000"), ("Memo", "lunch")]),
                      ("Send", [("To", "alice@example.com"), ("Subject", "Hello"), ("Message", "Dear Alice")])])
    func aFormTellsEachFieldInOneText(button: String, fields: [(String, String)]) async throws {
        app.add(9, "AXGroup")
        for (place, field) in fields.enumerated() {
            app.add(Int32(10 + place), "AXTextField", label: field.0, value: .text(field.1), to: 9)
        }
        app.addButton(20, button, to: 9)
        let told = try #require(try await harness.signals(harness.ref(button)).surroundingsWithValues.texts)
        #expect(Set(told) == Set(fields.map { "\($0.0): \($0.1)" }))
    }

    /// In a list a field names the item. Anywhere else, and in every page, it is told by its label.
    @Test(arguments: [("AXTable", nil), ("AXTable", "Name"), ("AXTable", "PIN"), ("AXGroup", nil), ("AXGroup", "To"), ("AXGroup", "Verification code"),
                      ("AXWebArea", "To"), ("AXWebArea", nil)] as [(String, String?)])
    func theValueOfAFieldIsToldOnlyWhereItNamesAnItemOrForATargetThatSends(container: String, label: String?) async throws {
        app.add(8, container)
        for row in [Int32(20), 30] {
            app.add(row, container == "AXGroup" ? "AXGroup" : "AXRow", to: container == "AXGroup" && row == 30 ? FakeApp.root : 8)
            app.add(row + 1, "AXTextField", label: label, value: .text("alice \(row)"), to: row)
            app.addButton(row + 2, "Send \(row)", to: row)
        }
        let isSecret = label == "PIN" || label == "Verification code", signals = try await harness.signals(harness.ref("Send 20"))
        let names: [String] = label.map { [$0] } ?? []
        let namesItem = container == "AXTable" && !isSecret
        let whole = [label.map { "\($0): alice 20" } ?? "alice 20"]
        #expect(signals.surroundings.texts == (namesItem ? whole : names))
        #expect(signals.surroundingsWithValues.texts == (isSecret ? names : whole))
        #expect(signals.surroundings.hiddenValues == (isSecret ? [0] : []) && signals.surroundingsWithValues.hiddenValues == (isSecret ? [0] : []))
    }

    /// The name of a link is not around it, also when a text in the link has it.
    @Test(arguments: [true, false]) func aLinkInALoneGroupIsToldByTheGroup(hasTextInside: Bool) async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXStaticText", value: .text("Alice"), to: 9)
        app.add(11, "AXLink", label: "Delete", to: 9) { $0.canPress = true }
        if hasTextInside { app.add(12, "AXStaticText", value: .text("Delete"), to: 11) }
        let ref = try #require(try await harness.observe().elements.first { $0.role == "AXLink" }).ref
        #expect(try await harness.signals(ref).surroundings.texts == ["Alice"])
        app.change { state in state.change(10) { $0.value = .text("Bob") } }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.surroundingsChanged))
    }

    /// The name is the first text and the button is at the end, and the name can have a label of its own.
    @Test(arguments: [nil, "Sender"]) func theFirstTextOfTheItemIsAlwaysTold(label: String?) async throws {
        app.add(9, "AXTable")
        app.add(10, "AXRow", to: 9)
        app.add(11, "AXStaticText", label: label, value: .text("Alice"), to: 10)
        for (id, text) in [(Int32(12), "Invoice"), (13, "Dear all"), (14, "2 MB"), (15, "Inbox")] {
            app.add(id, "AXStaticText", value: .text(text), to: 10)
        }
        app.addButton(16, "Delete", to: 10)
        #expect(try await surroundings() == ["Inbox", "2 MB", "Alice"])
    }

    @Test func aTextFarFromTheTargetIsNotTold() async throws {
        app.add(9, "AXToolbar")
        app.addButton(10, "Delete", to: 9)
        app.add(11, "AXGroup")
        app.add(12, "AXStaticText", value: .text("Inbox"), to: 11)
        #expect(try await harness.signals(harness.ref("Delete")).surroundings.texts == [])
    }

    @Test func aSecureFieldTellsNothingAndWhatWasNotReadIsUnknown() async throws {
        app.add(9, "AXGroup")
        app.addSecureField(10, "secret", to: 9)
        app.addButton(11, "Delete", to: 9)
        let told = try await harness.signals(harness.ref("Delete")).surroundings
        #expect(told.texts == ["Password"] && told.hiddenValues == [0])
        #expect(app.change { $0.secretReads } == 0)
        app.add(12, "AXStaticText", value: .text("Alice"), to: 9) { $0.attributes.unread = [.value] }
        #expect(try await harness.signals(harness.ref("Delete")).surroundings == .unknown)
    }

    /// The pane shows another name after the person was asked, before the action or during its last look.
    @Test(arguments: [true, false])
    func anActionIsNotAboutAnotherNameThanTheOneThatWasTold(isLate: Bool) async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXTextField", label: "Name", value: .text("Alice"), to: 9)
        app.addButton(11, "Delete", to: 9)
        let ref = try await harness.ref("Delete")
        #expect(try await harness.signals(ref).surroundingsWithValues.texts == ["Name: Alice"])
        let change: @Sendable () -> Void = { [app] in app.change { state in state.change(10) { $0.value = .text("Bob") } } }
        if isLate { harness.validity.during(1, change) } else { change() }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
        // Asked again, the person sees the other name.
        #expect(try await harness.signals(ref).surroundingsWithValues.texts == ["Name: Bob"])
        #expect(try await harness.perform(.click(.element(ref))).error == nil)
        #expect(app.pressed == [11])
    }

    // MARK: - List items

    @Test func aControlInARowOrInOneOfSeveralAlikeGroupsIsInAListItem() async throws {
        app.add(9, "AXTable")
        app.add(10, "AXRow", to: 9)
        app.addButton(11, "Cancel order", to: 10)
        for id in [Int32(20), 30] {
            app.add(id, "AXGroup")
            app.add(id + 1, "AXStaticText", value: .text("Transfer \(id)"), to: id)
            app.addButton(id + 2, "Cancel", to: id)
        }
        #expect(try await harness.signals(harness.ref("Cancel order")).isInListItem == true)
        _ = try await harness.observe()
        let cancel = try #require(harness.driver.references.reference(to: FakeApp.element(22), in: FakeApp.leased))
        #expect(try await harness.signals(cancel).isInListItem == true)
    }

    @Test func aControlInADialogIsInNoListItem() async throws {
        app.add(9, "AXSheet")
        app.add(10, "AXStaticText", value: .text("Discard the draft?"), to: 9)
        app.addButton(11, "Cancel", to: 9)
        app.addButton(12, "Discard", to: 9)
        #expect(try await harness.signals(harness.ref("Cancel")).isInListItem == false)
    }

    /// Only a split view says that its parts are panes. A card can hold a scroll area or a toolbar too.
    @Test(arguments: [("AXSplitGroup", 9, "AXGroup", false), ("AXGroup", 9, "AXScrollArea", nil), ("AXGroup", 20, "AXScrollArea", nil),
                      ("AXGroup", 9, "AXToolbar", nil)] as [(String, Int32, String, Bool?)])
    func onlyAPartOfASplitViewIsAPane(parent: String, holder: Int32, part: String, expected: Bool?) async throws {
        app.add(8, parent)
        app.add(9, "AXGroup", to: 8)
        app.addButton(10, "Save", to: 9)
        app.add(20, "AXGroup", to: 8)
        app.add(21, "AXStaticText", value: .text("Folders"), to: 20)
        app.add(22, part, to: holder)
        #expect(try await harness.signals(harness.ref("Save")).isInListItem == expected)
    }

    /// Two groups beside a splitter or in a toolbar are parts of the window. A page can claim both roles, and
    /// a group beside one with the same button can be an item everywhere.
    @Test(arguments: ["AXSplitter", "AXToolbar"], [(false, "Edit", false), (true, "Edit", nil), (false, "Save", true)] as [(Bool, String, Bool?)])
    func groupsBesideASplitterOrInAToolbarAreNoItems(part: String, place: (isWeb: Bool, other: String, expected: Bool?)) async throws {
        app.add(8, place.isWeb ? "AXWebArea" : "AXGroup")
        app.add(9, part == "AXToolbar" ? "AXToolbar" : "AXGroup", to: 8)
        if part == "AXSplitter" { app.add(40, "AXSplitter", to: 9) }
        for (id, name) in [(Int32(10), "Save"), (20, place.other)] {
            app.add(id, "AXGroup", to: 9)
            app.addButton(id + 1, name, to: id)
            app.add(id + 2, "AXStaticText", value: .text("Part \(id)"), to: id)
        }
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(11), in: FakeApp.leased))
        #expect(try await harness.signals(ref).isInListItem == place.expected)
    }

    /// A splitter does not say what is in the parts beside it: two of them with the same button can be items.
    @Test(arguments: [("Save", nil), ("Edit", false)] as [(String, Bool?)])
    func aPartBesideASplitterWithTheSameButtonMayBeAnItem(other: String, expected: Bool?) async throws {
        app.add(9, "AXGroup")
        for (id, name) in [(Int32(10), "Save"), (20, other)] {
            app.add(id, "AXScrollArea", to: 9)
            app.addButton(id + 1, name, to: id)
        }
        app.add(30, "AXSplitter", to: 9)
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(11), in: FakeApp.leased))
        #expect(try await harness.signals(ref).isInListItem == expected)
    }

    /// Lists and tables side by side can be items, and whether scroll areas are is not known.
    @Test(arguments: [("AXList", true), ("AXTable", true), ("AXScrollArea", nil), ("AXTabGroup", nil), ("AXWebArea", nil)] as [(String, Bool?)])
    func aContainerBesideAnotherWithTheSameButton(role: String, expected: Bool?) async throws {
        app.add(9, "AXGroup")
        for id in [Int32(10), 30] {
            app.add(id, role, to: 9)
            app.add(id + 1, "AXStaticText", value: .text("Order \(id)"), to: id)
            app.addButton(id + 2, "Cancel", to: id)
        }
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(12), in: FakeApp.leased))
        #expect(try await harness.signals(ref).isInListItem == expected)
    }

    /// Only one of the cards can be cancelled, and nothing says that they are not items.
    @Test func aCardThatAloneHasTheButtonIsNotTakenForAPane() async throws {
        app.add(8, "AXScrollArea")
        for id in [Int32(20), 30, 40] {
            app.add(id, "AXGroup", to: 8)
            app.add(id + 1, "AXStaticText", value: .text("Order \(id)"), to: id)
        }
        app.addButton(32, "Cancel", to: 30)
        #expect(try await harness.signals(harness.ref("Cancel")).isInListItem == nil)
    }

    /// A group beside a group of another shape can be a pane or an item.
    @Test func itIsUnknownBesideAnotherGroupAndWhenNotEverythingWasRead() async throws {
        app.add(9, "AXGroup")
        app.addButton(10, "Save", to: 9)
        app.add(20, "AXGroup")
        app.add(21, "AXStaticText", value: .text("Folders"), to: 20)
        #expect(try await harness.signals(harness.ref("Save")).isInListItem == nil)

        let cut = Harness(app: app, calls: app, windows: app, limits: WindowTree.Limits(elements: 1500, depth: 64, childrenPerElement: 2))
        app.change { state in state.change(FakeApp.root) { $0.children = [11, 20, 9] } }
        app.addButton(11, "Close")
        app.change { state in state.change(FakeApp.root) { $0.children = [11, 20, 9] } }
        #expect(try await cut.signals(cut.ref("Close")).isInListItem == nil)
    }

    // MARK: - Dialogs and bars

    private func isInDialogOrBar() async throws -> Bool? { try await harness.signals(harness.ref("Cancel")).isInDialogOrBar }

    /// In web content the page claims a sheet of its own each time.
    @Test(arguments: [
        ("AXSheet", false, true), ("AXPopover", false, true), ("AXToolbar", false, true), ("AXGroup", false, false), ("AXScrollArea", false, false),
        ("AXSheet", true, nil), ("AXGroup", true, nil),
    ] as [(String, Bool, Bool?)])
    func aDialogOrBarIsOnlyKnownOutsideOfWebContent(role: String, isWeb: Bool, expected: Bool?) async throws {
        app.add(9, role)
        if isWeb {
            app.add(10, "AXWebArea", to: 9)
            app.add(11, "AXSheet", to: 10)
        }
        app.add(12, "AXGroup", to: isWeb ? 11 : 9)
        app.addButton(13, "Cancel", to: 12)
        #expect(try await isInDialogOrBar() == expected)
    }

    /// The parents name a web area that the children leave out, or they break off.
    @Test(arguments: [20, 99] as [Int32]) func aToolbarThatMayBeOfAPageProvesNothing(parent: Int32) async throws {
        app.add(9, "AXToolbar") { $0.links[.parent] = parent }
        app.addButton(10, "Cancel", to: 9)
        app.change { $0.elements[20] = FakeElement(attributes: AXAttributes(role: "AXWebArea")) }
        #expect(try await isInDialogOrBar() == nil)
    }

    /// The toolbar of a card is no place where Cancel only closes something.
    @Test func aToolbarInACardIsNoBarOfTheWindow() async throws {
        for id in [Int32(10), 30] {
            app.add(id, "AXGroup")
            app.add(id + 1, "AXStaticText", value: .text("Order \(id)"), to: id)
        }
        app.add(12, "AXToolbar", to: 10)
        app.addButton(13, "Cancel", to: 12)
        #expect(try await isInDialogOrBar() == false)
    }

    @Test(arguments: [("AXDialog", true), ("AXSystemDialog", true), ("AXStandardWindow", false), ("AXFloatingWindow", false)])
    func aWindowSaysWhetherItIsADialog(subrole: String, expected: Bool) async throws {
        app.change { state in state.change(FakeApp.root) { $0.attributes.subrole = subrole } }
        app.addButton(10, "Cancel")
        #expect(try await isInDialogOrBar() == expected)
    }

    /// Another one with this subrole may close a tab or a card.
    @Test(arguments: [true, false]) func theButtonThatClosesTheWindowIsKnownByItsPlace(isInTitleBar: Bool) async throws {
        app.add(9, "AXGroup")
        app.addButton(10, "Cancel", to: isInTitleBar ? FakeApp.root : 9)
        app.change { state in state.change(10) { $0.attributes.subrole = "AXCloseButton" } }
        #expect(try await isInDialogOrBar() == isInTitleBar)
    }

    @Test func aWindowThatDidNotSayWhatItIsMayBeADialog() {
        let button = AXAttributes(role: "AXButton")
        #expect(AccessibilityDriver.isInDialogOrBar([AXAttributes(role: "AXWindow", isSecure: true), button]) { _ in false } == nil)
        #expect(AccessibilityDriver.isInDialogOrBar([AXAttributes(role: "AXWindow"), button]) { _ in false } == false)
    }

    // MARK: - Web content

    /// A button in a group. The parent of the group is what contains it, or what it says itself.
    @Test(arguments: [("AXGroup", nil, false), ("AXWebArea", nil, true), ("AXGroup", 20, true), ("AXGroup", 99, nil)] as [(String, Int32?, Bool?)])
    func webContentIsRuledOutOnlyByTheWholePath(role: String, parent: Int32?, expected: Bool?) async throws {
        app.add(8, role)
        app.add(9, "AXGroup", to: 8) { $0.links[.parent] = parent }
        app.addButton(10, "Save", to: 9)
        // Listed nowhere, and there is no element 99.
        app.change { $0.elements[20] = FakeElement(attributes: AXAttributes(role: "AXWebArea")) }
        #expect(try await harness.signals(harness.ref("Save")).isInWebContent == expected)
    }

    @Test(arguments: [true, false]) func aTargetThatIsInWebContentByNowIsNotPressed(isLate: Bool) async throws {
        app.add(9, "AXGroup")
        app.addButton(10, "Save", to: 9)
        app.change { $0.elements[20] = FakeElement(attributes: AXAttributes(role: "AXWebArea")) }
        let ref = try await harness.ref("Save")
        #expect(try await harness.signals(ref).isInWebContent == false)
        let change: @Sendable () -> Void = { [app] in app.change { state in state.change(9) { $0.links[.parent] = 20 } } }
        if isLate { harness.validity.during(1, change) } else { change() }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    /// The parents lead past the web area that is on the path from the window.
    @Test func aWebAreaThatTheParentsLeaveOutCounts() async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXWebArea", to: 9)
        app.addButton(11, "Save", to: 10)
        app.change { state in state.change(11) { $0.links[.parent] = 9 } }
        #expect(try await harness.signals(harness.ref("Save")).isInWebContent == true)
    }
}
