import SeatCore
import Testing
@testable import AXDriver

/// What the person sees of the texts and fields around a target.
@Suite struct ShownTextsTests {
    private let harness = Harness()
    private var app: FakeApp { harness.app }

    private enum Part {
        case text(String), field(String?, String), secure(String?), button(String), popUp(String?, String)
    }

    /// The parts stand in one group in this order, and the target is the last of them.
    private func shown(_ parts: [Part], in role: String = "AXGroup", list: String? = nil, page: Bool = false, by target: String = "Send") async throws -> TargetSignals {
        var parent = FakeApp.root
        if page {
            app.add(7, "AXWebArea", to: parent)
            parent = 7
        }
        if let list {
            app.add(8, list, to: parent)
            parent = 8
        }
        app.add(9, role, to: parent)
        for (place, part) in (parts + [.button(target)]).enumerated() {
            let id = Int32(10 + place)
            switch part {
            case .text(let text): app.add(id, "AXStaticText", value: .text(text), to: 9)
            case .field(let label, let value): app.add(id, "AXTextField", label: label, value: value.isEmpty ? nil : .text(value), to: 9)
            case .secure(let label):
                app.add(id, "AXTextField", label: label, value: .text("hunter2"), to: 9) { field in
                    field.attributes.subrole = "AXSecureTextField"
                    field.attributes.isSecure = true
                }
            case .button(let name): app.addButton(id, name, to: 9)
            case .popUp(let label, let value): app.add(id, "AXPopUpButton", label: label, value: .text(value), to: 9)
            }
        }
        return try await harness.signals(harness.ref(target))
    }

    @Test func aFieldTakesTheTextDirectlyBeforeItAsItsLabel() async throws {
        let told = try await shown([.text("To:"), .field(nil, "Kim 110-234"), .text("Amount"), .field(nil, "50000"), .field(nil, "lunch")])
        #expect(told.surroundingsWithValues.texts == ["lunch", "Amount: 50000", "To: Kim 110-234"])
        #expect(told.surroundingsWithValues.leftOut == 0)
        // Beside another button the values stay out, and what has no name at all is counted.
        #expect(told.surroundings.texts == ["Amount", "To"] && told.surroundings.leftOut == 1)
    }

    @Test func aTextInAnotherGroupIsNoLabel() async throws {
        app.add(5, "AXGroup")
        app.add(6, "AXStaticText", value: .text("Password"), to: 5)
        #expect(try await shown([.field(nil, "50000")]).surroundingsWithValues.texts == ["50000"])
    }

    /// The label must not push the value out of the line, and a sentence is not lost by being a label.
    @Test func aLongLabelLeavesThePlaceToTheValue() async throws {
        let sentence = "How much do you want to transfer to Kim"
        #expect(try await shown([.text(sentence), .field(nil, "50000")]).surroundingsWithValues.texts == ["How much do you\u{2026}: 50000", sentence])
    }

    @Test func whatHasNoPlaceIsCountedAndNumbersComeFirst() async throws {
        let told = try await shown([
            .field("To", "Kim"), .field("Copy", ""), .field("Bank", "First"), .field("Memo", "lunch"), .field("Amount", "50000"), .text("Transfers are final."),
        ]).surroundingsWithValues
        #expect(told.texts == ["Amount: 50000", "To: Kim", "Bank: First"])
        #expect(told.leftOut == 3)
    }

    /// The total of an order often is a text and no field.
    @Test func anotherTextThatHasNoPlaceIsCountedToo() async throws {
        let told = try await shown([.field("Name", "Kim"), .text("Total 50000"), .text("Free delivery"), .text("See the terms")]).surroundingsWithValues
        #expect(told.texts == ["Name: Kim", "Total 50000", "See the terms"] && told.leftOut == 1)
    }

    @Test(arguments: ["Code", "Token", "API key", "Card number", "Recovery phrase", "PIN", "카드번호", "복구 코드"], [true, false])
    func ofASecretFieldOnlyTheLabelIsShown(label: String, isOwn: Bool) async throws {
        let field: [Part] = isOwn ? [.field(label, "4321987")] : [.text(label), .field(nil, "4321987")]
        for told in [try await shown(field)].flatMap({ [$0.surroundings, $0.surroundingsWithValues] }) {
            #expect(told.texts == [label] && told.hiddenValues == [0] && told.leftOut == 0)
        }
    }

    @Test func anEmptySecretFieldLooksLikeAFilledOne() async throws {
        let empty = try await shown([.field("PIN", "")]).surroundingsWithValues
        #expect(empty.texts == ["PIN"] && empty.hiddenValues == [0])
    }

    @Test(arguments: ["AXTable", "AXList"], [true, false])
    func aFieldInARowBesideASecretWordIsNotShown(list: String, page: Bool) async throws {
        let told = try await shown([.field(nil, "4321987"), .text("Bank"), .text("PIN")], in: list == "AXTable" ? "AXRow" : "AXGroup", list: list, page: page)
        for told in [told.surroundings, told.surroundingsWithValues] {
            #expect(told.texts?.contains { $0.contains("4321987") } == false)
            #expect(told.texts?.contains("PIN") == true && told.leftOut == 1)
        }
    }

    @Test func theNameOfARowKeepsAPlaceBesideItsFields() async throws {
        let told = try await shown([.text("Order 1"), .text("open"), .field("Name", "Kim"), .field("City", "Seoul"), .field("Total", "50000")], in: "AXRow", list: "AXTable")
        #expect(told.surroundingsWithValues.texts == ["Total: 50000", "Name: Kim", "Order 1"])
        #expect(told.surroundingsWithValues.leftOut == 2)
    }

    /// Some fields have what is typed as a text inside.
    @Test func aTextInsideAFieldTellsNothing() async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXTextArea", label: "PIN", value: .text("4321987"), to: 9)
        app.add(11, "AXStaticText", value: .text("4321987"), to: 10)
        app.addButton(12, "Send", to: 9)
        #expect(try await harness.signals(harness.ref("Send")).surroundingsWithValues.texts == ["PIN"])
    }

    /// A part of a number is another number.
    @Test(arguments: [("Pay back 1,250,000 won to", "Pay back\u{2026}"), ("Fee of USD 1,250.50 due", "Fee of\u{2026}"), ("Raise by - 1,250 a month", "Raise by\u{2026}"),
                      ("보낼금액은최대 1,250,000원까지", "보낼금액은최대\u{2026}"), ("Up to 5 hundred thousand", "Up to\u{2026}"), ("Send 50 won to the seller", "Send 50 won to\u{2026}"),
                      ("1,250,000 won or more", "1,250,000 won o\u{2026}"), ("1,250,000,000 won or more", "\u{2026}")])
    func aLabelIsNotCutInsideOfANumber(label: String, start: String) async throws {
        let told = try await shown([.field(label, "Kim")]).surroundingsWithValues
        #expect(told.texts == ["\(start): Kim"])
    }

    @Test(arguments: ["Amount", "금액", "Total"], [true, false]) func anAmountGoesBeforeOtherFields(label: String, isOwn: Bool) async throws {
        let amount: [Part] = isOwn ? [.field(label, "fifty")] : [.text(label), .field(nil, "fifty")]
        let told = try await shown([.field("To", "110-234"), .field("Phone", "010"), .field("Bank", "3")] + amount).surroundingsWithValues
        #expect(told.texts == ["To: 110-234", "Phone: 010", "\(label): fifty"] && told.leftOut == 1)
    }

    @Test func anAmountTakesThePlaceOfNoOtherText() async throws {
        let parts: [Part] = [.text("Alice"), .text("open"), .text("today"), .field("Amount", "fifty"), .field("Memo", "lunch")]
        let told = try await shown(parts, in: "AXRow", list: "AXTable").surroundingsWithValues
        #expect(told.texts == ["Amount: fifty", "Memo: lunch", "Alice"])
    }

    /// Often it names the item.
    @Test func theFirstFieldStaysBesideManyAmounts() async throws {
        let told = try await shown([
            .field("Name", "Alice"), .field("Amount", "ten"), .field("Total", "eleven"), .field("Price", "nine"),
        ]).surroundingsWithValues
        #expect(told.texts?.contains("Name: Alice") == true && told.leftOut == 1)
    }

    /// One amount is enough. To whom matters as well.
    @Test(arguments: [["From", "To", "Amount", "Total"], ["출금 계좌", "받는 분", "이체 금액", "총액"]], [true, false])
    func aSecondAmountDoesNotHideTheRecipient(labels: [String], isInPage: Bool) async throws {
        let fields = zip(labels, ["110-1", "Alice 220-5", "50000", "50100"]).map { Part.field($0, $1) }
        let told = try await shown(fields, page: isInPage, by: "Transfer").surroundingsWithValues
        #expect(told.texts == ["\(labels[0]): 110-1", "\(labels[1]): Alice 220-5", "\(labels[2]): 50000"] && told.leftOut == 1)
    }

    /// Values with a number come first, but a second amount gives way to the recipient, whose value has none.
    @Test(arguments: [["From", "To", "Amount", "Total"], ["출금 계좌", "받는 분", "이체 금액", "총액"]], [true, false])
    func aSecondAmountGivesWayToAFieldWithoutANumber(labels: [String], isInPage: Bool) async throws {
        let fields = zip(labels, ["Savings", "Alice", "50000", "50100"]).map { Part.field($0, $1) }
        let told = try await shown(fields, page: isInPage, by: "Transfer").surroundingsWithValues
        #expect(Set(told.texts ?? []) == Set(["\(labels[0]): Savings", "\(labels[1]): Alice", "\(labels[2]): 50000"]) && told.leftOut == 1)
    }

    /// Only a field whose value is shown takes the place of an amount, or the person reads 10 and approves 50000.
    @Test func aSecondAmountNeverGivesWayToAFieldThatShowsNoValue() async throws {
        let told = try await shown([.field("To", "Kim"), .field("Price", "10"), .field("Total", "50000"), .field("Memo", "")], by: "Transfer").surroundingsWithValues
        #expect(Set(told.texts ?? []) == ["To: Kim", "Price: 10", "Total: 50000"] && told.leftOut == 1)
    }

    /// A field that stands after the amount is no recipient of it: the amount is not cut down for it.
    @Test func aSecondAmountGivesWayOnlyToAFieldBeforeIt() async throws {
        let told = try await shown([.field("Price", "10"), .field("Total", "50000"), .field("To", "Kim"), .field("Memo", "lunch")], by: "Transfer").surroundingsWithValues
        #expect(Set(told.texts ?? []) == ["Price: 10", "Total: 50000", "To: Kim"] && told.leftOut == 1)
    }

    @Test func anAmountTakesThePlaceOfTheLastFieldInTheWindow() async throws {
        let told = try await shown([.field("From", "110-1"), .field("To", "Alice"), .field("Date", "today"), .popUp("Amount", "50000")]).surroundingsWithValues
        #expect(Set(told.texts ?? []) == ["From: 110-1", "To: Alice", "Amount: 50000"] && told.leftOut == 1)
    }

    /// The limit of this form of the prompt.
    @Test func anAmountOutsideOfTheGroupIsNotShown() async throws {
        app.add(30, "AXGroup")
        app.add(31, "AXTextField", label: "Amount", value: .text("50000"), to: 30)
        let told = try await shown([.text("Kim")]).surroundingsWithValues
        #expect(told.texts == ["Kim"])
        // But the prompt says that something is missing.
        #expect(told.leftOut == 1)
    }

    /// Its label is shown, so nothing about it is missing.
    @Test func anEmptyFieldBehindTheShownTextAmountIsNotCountedAsMissing() async throws {
        let told = try await shown([.text("Amount"), .field(nil, "")]).surroundingsWithValues
        #expect(told.texts == ["Amount"] && told.leftOut == 0)
    }

    /// The amounts of other rows are about other items.
    @Test func theAmountsOfOtherRowsAreNotCountedBesideAButtonInARow() async throws {
        app.add(30, "AXTable")
        app.add(31, "AXRow", to: 30)
        app.add(32, "AXTextField", label: "Amount", value: .text("70"), to: 31)
        let told = try await shown([.text("Kim")], in: "AXRow", list: "AXTable").surroundingsWithValues
        #expect(told.texts == ["Kim"] && told.leftOut == 0)
    }

    @Test(arguments: [true, false]) func aPopUpButtonInTheGroupIsShownWhereAPlaceIsLeft(isOwn: Bool) async throws {
        let popUp: [Part] = isOwn ? [.popUp("Account", "Savings")] : [.text("Account"), .popUp(nil, "Savings")]
        let told = try await shown([.text("Kim")] + popUp)
        #expect(told.surroundingsWithValues.texts?.contains("Kim") == true && told.surroundingsWithValues.texts?.last == "Account: Savings")
        #expect(told.surroundingsWithValues.leftOut == 0)
        // Beside another button its value stays out.
        #expect(told.surroundings.texts?.contains { $0.contains("Savings") } == false && told.surroundings.leftOut == 1)
    }

    @Test func aPopUpButtonTakesNoPlaceButCounts() async throws {
        let told = try await shown([.field("To", "Kim"), .field("Bank", "First"), .popUp("Account", "Savings"), .field("Memo", "lunch")]).surroundingsWithValues
        #expect(told.texts == ["Memo: lunch", "Bank: First", "To: Kim"] && told.leftOut == 1)
        let texts = try await shown([.text("Alice"), .text("open"), .popUp("Amount", "50000"), .text("today")]).surroundingsWithValues
        #expect(texts.texts == ["today", "open", "Alice"] && texts.leftOut == 1)
    }

    @Test func aPopUpButtonWithAnAmountGoesBeforeOtherFields() async throws {
        let told = try await shown([.field("To", "Kim"), .field("Bank", "First"), .popUp("Amount", "50000"), .field("Memo", "lunch")]).surroundingsWithValues
        #expect(told.texts?.contains("Amount: 50000") == true && told.texts?.contains("To: Kim") == true && told.leftOut == 1)
    }

    /// Nobody can tell what one without a label holds.
    @Test(arguments: [nil, "PIN", "Password", "Card number", "Recovery phrase", "인증번호"], [true, false])
    func aSecretInTheGroupIsHiddenOrCounted(label: String?, isInPage: Bool) async throws {
        let told = try await shown([.text("Pay Kim"), .field(label ?? "PIN", "4821 7733"), .popUp(label, "4821 7733")], page: isInPage)
        for told in [told.surroundings, told.surroundingsWithValues] {
            #expect(told.texts == [label ?? "PIN", "Pay Kim"] && told.hiddenValues == [0] && told.leftOut == 1)
        }
    }

    /// It belongs to something else.
    @Test func aPopUpButtonInAnotherGroupIsNotShown() async throws {
        app.add(8, "AXGroup")
        for (item, name) in [(Int32(100), "Carol"), (200, "Alice")] {
            app.add(item, "AXGroup", to: 8)
            app.add(item + 1, "AXStaticText", value: .text(name), to: item)
            app.add(item + 2, "AXPopUpButton", label: "Role", value: .text("Role of \(name)"), to: item)
        }
        app.addButton(300, "Send", to: 8)
        let told = try await harness.signals(harness.ref("Send")).surroundingsWithValues
        #expect(told.texts?.contains { $0.contains("Role") } == false)
    }

    /// In a window with a list the driver compares only the nearest texts and some fields. An amount is shown from farther
    /// away, so it counts as well, with the text that names it, before the action and during its last look.
    @Test(arguments: ["AXTextArea", "AXTextField", "AXPopUpButton"], [true, false])
    func whatThePromptShowsIsCompared(role: String, changesLabel: Bool) async throws {
        for isBefore in [true, false] {
            let harness = Harness(), app = harness.app
            app.add(29, "AXTable")
            app.add(40, "AXGroup")
            for (id, text) in [(Int32(41), "To Kim"), (42, "Amount"), (44, "Free"), (45, "Safe"), (46, "Fast")] {
                app.add(id, "AXStaticText", value: .text(text), to: 40)
                if id == 42 { app.add(43, role, value: .text("5"), to: 40) }
            }
            app.add(47, "AXTextField", label: "Memo", value: .text("lunch"), to: 40)
            app.add(48, "AXTextField", label: "Bank", value: .text("First"), to: 40)
            app.addButton(49, "Send", to: 40)
            let ref = try await harness.ref("Send")
            #expect(try await harness.signals(ref).surroundingsWithValues.texts?.contains("Amount: 5") == true)
            let change: @Sendable () -> Void = {
                app.change { state in state.change(changesLabel ? 42 : 43) { $0.value = .text(changesLabel ? "Fee" : "5000") } }
            }
            if isBefore { change() } else { harness.validity.during(1, change) }
            #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == .notDispatched(.surroundingsChanged), "\(isBefore)")
            #expect(app.pressed.isEmpty)
        }
    }

    @Test func onlyAWindowWithoutAnyOtherTextHasNoFurtherText() async throws {
        app.addButton(20, "OK")
        app.addButton(21, "Cancel")
        #expect(try await harness.signals(harness.ref("OK")).surroundings.leftOut == 0)
        app.add(9, "AXToolbar")
        app.addButton(10, "Delete", to: 9)
        app.add(11, "AXGroup")
        app.add(12, "AXStaticText", value: .text("5 min ago"), to: 11)
        let told = try await harness.signals(harness.ref("Delete")).surroundings
        #expect(told.texts == [] && told.leftOut == 1)
    }

    @Test func aSecureFieldWithoutALabelIsCounted() async throws {
        let told = try await shown([.secure(nil)]).surroundings
        #expect(told.texts == [] && told.leftOut == 1)
    }
}
