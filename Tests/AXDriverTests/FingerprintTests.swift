import SeatCore
import Testing
@testable import AXDriver

@Suite struct FingerprintTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    /// A row with a name and a button in cells of their own.
    private func addRow(_ id: Int32, _ name: String?, role: String = "AXRow") {
        app.add(id, role)
        app.add(id + 1, "AXCell", to: id)
        if let name { app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1) }
        app.add(id + 3, "AXCell", to: id)
        app.addButton(id + 4, "Delete", to: id + 3)
    }

    private func deleteButtons() async throws -> [ElementRef] {
        try await harness.observe().elements.filter { $0.label == "Delete" }.map(\.ref)
    }

    private func press(_ ref: ElementRef) async throws -> ActionError? {
        try await harness.perform(.click(.element(ref))).error
    }

    private func signalsAreStale(_ ref: ElementRef) async throws -> Bool {
        do {
            _ = try await harness.signals(ref)
            return false
        } catch AXPerceptionError.staleElement {
            return true
        }
    }

    /// The answer when observing again would not help.
    private func isIndistinct(_ ref: ElementRef) async throws -> Bool {
        #expect(try await press(ref) == .notDispatched(.unsupported))
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
        await #expect(throws: AXPerceptionError.indistinctElement) { try await harness.signals(ref) }
        return try await harness.observe().elements.first { $0.ref == ref }?.isDistinct == false
    }

    @Test(arguments: ["AXRow", "AXGroup"])
    func aRowReusedForOtherContentIsAnotherTarget(role: String) async throws {
        addRow(10, "Alice", role: role)
        addRow(20, "Carol", role: role)
        let refs = try await deleteButtons()
        #expect(try await !signalsAreStale(refs[0]))
        app.change { state in state.change(12) { $0.value = .text("Bob") } }
        #expect(try await signalsAreStale(refs[0]))
        #expect(try await press(refs[0]) == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
        #expect(try await press(refs[1]) == nil)
        #expect(app.pressed == [24])
        let after = try await deleteButtons()
        #expect(after[0] != refs[0])
        #expect(after[1] == refs[1])
    }

    /// The name is in one cell, two buttons are in another.
    private func addRowWithTwoButtons(_ id: Int32, _ name: String, row: String, cell: String) {
        app.add(id, row)
        app.add(id + 1, cell, to: id)
        app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1)
        app.add(id + 3, cell, to: id)
        app.addButton(id + 4, "Edit", to: id + 3)
        app.addButton(id + 5, "Delete", to: id + 3)
    }

    @Test(arguments: [["AXRow", "AXCell"], ["AXGroup", "AXGroup"]])
    func theNameOfAnotherButtonDoesNotNameTheRow(roles: [String]) async throws {
        addRowWithTwoButtons(10, "Alice", row: roles[0], cell: roles[1])
        addRowWithTwoButtons(20, "Carol", row: roles[0], cell: roles[1])
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(12) { $0.value = .text("Bob") } }
        #expect(try await signalsAreStale(ref))
        #expect(try await press(ref) == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
        #expect(try await !deleteButtons().contains(ref))
    }

    @Test func aRowReusedAfterTheAuthorizationIsNotPressed() async throws {
        addRow(10, "Alice")
        let ref = try await deleteButtons()[0]
        harness.validity.during(1) { [app] in app.change { state in state.change(12) { $0.value = .text("Bob") } } }
        _ = try await press(ref)
        #expect(app.pressed.isEmpty)
    }

    @Test(arguments: [nil, "today"])
    func aRowNamedByAFieldIsToldByIt(date: String?) async throws {
        addRow(10, date)
        app.add(15, "AXTextField", value: .text("a.txt"), to: 11)
        let ref = try await deleteButtons()[0]
        #expect(try await !signalsAreStale(ref))
        app.change { state in state.change(15) { $0.value = .text("b.txt") } }
        #expect(try await signalsAreStale(ref))
        #expect(try await press(ref) == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
    }

    @Test func aRowWithASecureFieldIsRefusedAndTheFieldIsNeverRead() async throws {
        addRow(10, "Alice")
        app.addSecureField(15, "secret", to: 11)
        #expect(try await isIndistinct(deleteButtons()[0]))
        #expect(app.change { $0.secretReads } == 0)
    }

    @Test func rowsThatDifferInANumberAreTold() async throws {
        for (id, number) in [(Int32(10), 5.0), (20, 9.0)] {
            addRow(id, "Invoice")
            app.add(id + 5, "AXStaticText", value: .number(number), to: id + 1)
        }
        let ref = try await deleteButtons()[0]
        app.change { state in
            state.change(15) { $0.value = .number(9) }
            state.change(25) { $0.value = .number(5) }
        }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func theOnlyItemOfAListIsToldByItsText() async throws {
        app.add(9, "AXList")
        app.add(10, "AXGroup", to: 9)
        app.add(11, "AXStaticText", value: .text("Alice"), to: 10)
        app.addButton(12, "Delete", to: 10)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(11) { $0.value = .text("Bob") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    /// Two items with a list inside. The name is an entry of it, or a field beside it.
    @Test(arguments: [("AXGroup", "AXList", "AXGroup"), ("AXGroup", "AXTable", "AXRow"), ("AXRow", "AXList", "AXGroup")], [true, false])
    func anItemWithAListInsideCountsWhole(roles: (String, String, String), isNamedInside: Bool) async throws {
        for (id, name) in [(Int32(10), "Alice"), (30, "Carol")] {
            app.add(id, roles.0)
            app.add(id + 1, roles.1, to: id)
            app.add(id + 2, roles.2, to: id + 1)
            app.add(id + 3, isNamedInside ? "AXStaticText" : "AXTextField", value: .text(name), to: isNamedInside ? id + 2 : id)
            app.add(id + 4, roles.2, to: id + 1)
            app.addButton(id + 5, "Delete", to: id + 4)
        }
        let ref = try await deleteButtons()[0]
        #expect(try await !signalsAreStale(ref))
        app.change { state in state.change(13) { $0.value = .text("Bob") } }
        #expect(try await signalsAreStale(ref))
        #expect(try await press(ref) == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
    }

    /// One table or list for each order, with the number in its first entry and the button in its last.
    @Test(arguments: [("AXTable", "AXRow"), ("AXList", "AXGroup")]) func aListThatIsTheItemCountsWhole(list: String, row: String) async throws {
        for (id, name) in [(Int32(10), "Order 17"), (30, "Order 18")] {
            app.add(id, list)
            app.add(id + 1, row, to: id)
            app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1)
            app.add(id + 3, row, to: id)
            app.add(id + 4, "AXStaticText", value: .text("2 items"), to: id + 3)
            app.addButton(id + 5, "Delete", to: id + 3)
        }
        let ref = try await deleteButtons()[0]
        #expect(try await harness.signals(ref).surroundings.texts == ["2 items", "Order 17"])
        app.change { state in state.change(12) { $0.value = .text("Order 19") } }
        #expect(try await signalsAreStale(ref))
        #expect(try await press(ref) == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
    }

    @Test func aNewRowOnTopKeepsTheOtherReferences() async throws {
        for row in Int32(1)...20 { addRow(row * 10, "Mail \(row)") }
        let before = try await harness.observe().elements.map(\.ref)
        addRow(300, "New")
        app.change { state in state.change(FakeApp.root) { $0.children = [300] + $0.children.filter { $0 != 300 } } }
        let after = Set(try await harness.observe().elements.map(\.ref))
        #expect(after.isSuperset(of: before))
        #expect(try await press(deleteButtons()[1]) == nil)
        #expect(app.pressed == [14])
    }

    /// The elements of two rows with the same text now show the row above theirs.
    @Test func amongRowsWithTheSameTextTheOrderTells() async throws {
        for (id, name) in [(Int32(10), "Alice"), (20, "Alice"), (30, "Carol")] { addRow(id, name) }
        let refs = try await deleteButtons()
        app.change { state in
            state.change(12) { $0.value = .text("New") }
            state.change(32) { $0.value = .text("Alice") }
        }
        for ref in refs { #expect(try await press(ref) == .notDispatched(.staleElement)) }
        #expect(app.pressed.isEmpty)
    }

    @Test func oneOfTwoRowsWithTheSameTextIsPressedWhileNothingChanges() async throws {
        addRow(10, "Alice")
        addRow(20, "Alice")
        #expect(try await press(deleteButtons()[1]) == nil)
        #expect(app.pressed == [24])
    }

    @Test func aRowWithTheSameTextAtAnotherPlaceIsAnotherTarget() async throws {
        addRow(10, "Alice")
        let ref = try await deleteButtons()[0]
        addRow(20, "Alice")
        app.change { state in state.change(FakeApp.root) { $0.children = [20, 10] } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func aListWithoutRowsIsToldByItsTexts() async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXStaticText", value: .text("Alice"), to: 9)
        app.addButton(11, "Delete", to: 9)
        app.add(12, "AXStaticText", value: .text("Carol"), to: 9)
        app.addButton(13, "Delete", to: 9)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(10) { $0.value = .text("Bob") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func rowsThatNothingTellsApartAreNeverPressed() async throws {
        addRow(10, nil)
        addRow(20, nil)
        #expect(try await isIndistinct(deleteButtons()[0]))
    }

    @Test func buttonsWithoutNamesThatLookAlikeAreNeverPressed() async throws {
        app.add(9, "AXToolbar")
        app.addButton(10, nil, to: 9)
        app.addButton(11, nil, to: 9)
        app.addButton(12, "Reply", to: 9)
        let buttons = try await harness.observe().elements.filter { $0.role == "AXButton" }
        #expect(buttons.map(\.isDistinct) == [false, false, true])
        #expect(try await isIndistinct(buttons[0].ref))
    }

    @Test func aRowThatWasNotReadCompletelyIsNeverPressed() async throws {
        let harness = Harness(limits: WindowTree.Limits(elements: 1500, depth: 64, childrenPerElement: 2))
        harness.app.add(10, "AXRow")
        harness.app.addButton(11, "Delete", to: 10)
        harness.app.add(12, "AXStaticText", value: .text("Alice"), to: 10)
        harness.app.add(13, "AXStaticText", value: .text("Smith"), to: 10)
        let result = try await harness.perform(.click(.element(harness.ref("Delete"))))
        #expect(result.error == .notDispatched(.staleElement))
        #expect(harness.app.pressed.isEmpty)
    }

    @Test func aTargetInNoListIgnoresTheTextAroundIt() async throws {
        app.addButton(10, "Go")
        app.add(11, "AXStaticText", value: .text("12:00"))
        let ref = try await harness.ref("Go")
        app.change { state in state.change(11) { $0.value = .text("12:01") } }
        #expect(try await harness.ref("Go") == ref)
        #expect(try await press(ref) == nil)
        #expect(app.pressed == [10])
    }

    @Test func typingIntoAFieldOfARowKeepsItsReference() async throws {
        addRow(10, "Alice")
        app.add(15, "AXTextField", label: "Note", value: .text(""), to: 13) { $0.settable = [.value] }
        let ref = try await harness.ref("Note")
        #expect(try await harness.perform(.typeText("a", into: .element(ref))).isVerified)
        #expect(try await harness.perform(.typeText("b", into: .element(ref))).isVerified)
        #expect(try await harness.ref("Note") == ref)
    }

    @Test func typingIntoAFormKeepsItsOtherReferences() async throws {
        app.add(5, "AXGroup")
        app.add(6, "AXStaticText", value: .text("Folders"), to: 5)
        app.add(7, "AXGroup")
        for (id, name) in [(Int32(10), "Name"), (11, "Mail")] {
            app.add(id, "AXTextField", label: name, value: .text(""), to: 7) { $0.settable = [.value] }
        }
        app.addButton(12, "Send", to: 7)
        let seen = try await harness.observe().elements
        func ref(_ label: String) throws -> ElementRef { try #require(seen.first { $0.label == label }).ref }
        #expect(try await harness.perform(.typeText("Kim", into: .element(ref("Name")))).isVerified)
        #expect(try await harness.perform(.typeText("x", into: .element(ref("Mail")))).isVerified)
        #expect(try await press(ref("Send")) == nil)
        #expect(app.pressed == [12])
    }

    // MARK: - Texts that change by themselves

    @Test(arguments: ["12", "$45", "2026-12-25", "today", "Monday", "Dec 25, 2026", "25 December", "어제", "12월 25일", "3 unread", "1,024 new messages", "3개"])
    func aDateOrANumberIsRecognised(text: String) { #expect(PassingText.isDateOrNumber(text)) }

    @Test(arguments: ["", "Jane", "Mary", "Mai", "June Smith", "Sunny", "Order 1042", "일요", "A1"])
    func everythingElseIsAName(text: String) { #expect(!PassingText.isDateOrNumber(text)) }

    private func addRow(_ id: Int32, _ texts: [String], in list: Int32, role: String = "AXStaticText") {
        app.add(id, "AXRow", to: list)
        for (place, text) in texts.enumerated() { app.add(id + Int32(place) + 1, role, value: .text(text), to: id) }
        app.addButton(id + 9, "Delete", to: id)
    }

    @Test(arguments: [("AXStaticText", "3 min ago", "4 min ago"), ("AXProgressIndicator", "Step 1 of 9", "Step 2 of 9")])
    func aTextThatChangesByItselfNeitherEndsAnApprovalNorIsShown(role: String, before: String, after: String) async throws {
        app.add(9, "AXTable")
        addRow(10, ["Alice"], in: 9)
        app.add(15, role, value: .text(before), to: 10)
        let ref = try await deleteButtons()[0]
        let told = try await harness.signals(ref)
        #expect(told.surroundings.texts == ["Alice"])
        harness.validity.during(1) { [app] in app.change { state in state.change(15) { $0.value = .text(after) } } }
        #expect(try await press(ref) == nil)
        #expect(app.pressed == [19])
        #expect(try await harness.signals(ref) == told)
        app.change { state in state.change(11) { $0.value = .text("Bob") } }
        #expect(try await signalsAreStale(ref))
    }

    /// Alone or in an outer item that has a name, which does not name the entry in it.
    @Test(arguments: [true, false]) func anItemThatOnlyATimeNamesIsIndistinct(isInNamedItem: Bool) async throws {
        app.add(8, "AXRow")
        if isInNamedItem { app.add(7, "AXStaticText", value: .text("Monday"), to: 8) }
        app.add(9, "AXList", to: 8)
        addRow(10, ["5 min ago"], in: 9)
        #expect(try await isIndistinct(deleteButtons()[0]))
        #expect(try await press(deleteButtons()[0]) != nil)
        #expect(app.pressed.isEmpty)
    }

    /// The next message of the day would look the same without its time.
    @Test func aDateBesideATimeDoesNotNameAnItem() async throws {
        app.add(9, "AXTable")
        addRow(10, ["5 min ago", "today", "3 unread"], in: 9)
        addRow(30, ["Alice", "today", "3 unread"], in: 9)
        let buttons = try await harness.observe().elements.filter { $0.label == "Delete" }
        #expect(buttons.map(\.isDistinct) == [false, true])
    }

    @Test func itemsThatOnlyATimeTellsApartAreIndistinct() async throws {
        app.add(9, "AXTable")
        addRow(10, ["Dentist", "5 min ago"], in: 9)
        addRow(30, ["Dentist", "7 min ago"], in: 9)
        addRow(50, ["Meeting", "9 min ago"], in: 9)
        let buttons = try await harness.observe().elements.filter { $0.label == "Delete" }
        #expect(buttons.map(\.isDistinct) == [false, false, true])
    }

    /// Neither goes on by itself in a way that is known, and both can tell items apart.
    @Test(arguments: [["Dentist", "14:00"], ["45%"]]) func aTimeOfDayAndAPercentageCount(texts: [String]) async throws {
        app.add(9, "AXTable")
        addRow(10, texts, in: 9)
        let ref = try await deleteButtons()[0]
        #expect(try await harness.signals(ref).surroundings.texts?.sorted() == texts.sorted())
    }

    @Test func aCellWithATimeIsNamedByTheOtherCellsOfItsRow() async throws {
        app.add(9, "AXTable")
        app.add(10, "AXRow", to: 9)
        app.add(11, "AXCell", to: 10)
        app.add(12, "AXStaticText", value: .text("Alice"), to: 11)
        app.add(13, "AXCell", to: 10)
        app.add(14, "AXStaticText", value: .text("12:30:05"), to: 13)
        app.addButton(15, "Delete", to: 13)
        #expect(try await harness.signals(deleteButtons()[0]).surroundings.texts == ["Alice"])
    }

    // MARK: - Single rules

    /// An app can give a value to any element, also to one that usually has none.
    @Test(arguments: ["AXButton", "AXRow", "AXToolbar", "AXList"]) func aValueInTheItemCountsWhateverHasIt(role: String) async throws {
        app.add(9, "AXTable")
        for id in [Int32(10), 30] {
            app.add(id, "AXRow", to: 9)
            app.add(id + 1, "AXStaticText", value: .text("Row \(id)"), to: id)
            app.addButton(id + 2, "Delete", to: id)
            app.add(id + 3, role == "AXRow" ? "AXGroup" : role, label: "Part", to: id)
        }
        let changed: Int32 = role == "AXRow" ? 10 : 13
        app.change { state in state.change(changed) { $0.value = .text("open") } }
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(changed) { $0.value = .text("closed") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    /// Only one contact can be deleted, and its name is in a field. The same field in the other one shows a list.
    @Test func anItemBesideOneWithTheSameFieldCountsWithTheValuesOfItsFields() async throws {
        for (id, name) in [(Int32(10), "Alice"), (20, "Carol")] {
            app.add(id, "AXGroup")
            app.add(id + 1, "AXTextField", label: "Name", value: .text(name), to: id)
        }
        app.addButton(12, "Delete", to: 10)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(11) { $0.value = .text("Bob") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    /// Two icons without a name, in one group that has a text, or in two places that are no items.
    @Test(arguments: [("AXGroup", 9), ("AXToolbar", 20)] as [(String, Int32)])
    func aControlWithoutANameIsIndistinctBesideAnother(role: String, parent: Int32) async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXStaticText", value: .text("Alice"), to: 9)
        app.addButton(11, nil, to: 9)
        if parent != 9 { app.add(parent, role) }
        app.addButton(21, nil, to: parent)
        let button = try #require(try await harness.observe().elements.first { $0.role == "AXButton" })
        #expect(!button.isDistinct)
        #expect(try await press(button.ref) != nil)
        #expect(app.pressed.isEmpty)
    }

    /// The content beside a sidebar has a button, and a part with the same button, which is another item.
    @Test func aPartOfAPaneWithTheSameButtonDoesNotCount() async throws {
        app.add(5, "AXGroup")
        app.add(6, "AXStaticText", value: .text("Folders"), to: 5)
        app.add(10, "AXGroup")
        app.add(11, "AXStaticText", value: .text("Alice"), to: 10)
        app.addButton(12, "Delete", to: 10)
        app.add(20, "AXScrollArea", to: 10)
        app.add(21, "AXStaticText", value: .text("Carol"), to: 20)
        app.addButton(22, "Delete", to: 20)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(21) { $0.value = .text("Dave") } }
        #expect(try await press(ref) == nil)
        #expect(app.pressed == [12])
    }
}
