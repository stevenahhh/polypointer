import SeatCore
import Testing
@testable import AXDriver

/// Whatever names the item and was shown by the old choice is still shown, and no neighbour that it did not show. Only a
/// field with an amount may take the place of another field.
@Suite struct ShownNamesTests {
    enum Container: CaseIterable { case window, table, list, groups, unlikeGroups, pageTable, pageList, pageGroups }
    enum Name: CaseIterable { case text, field, title }
    enum Hanging: CaseIterable { case nothing, popover, sheet, dialogOfAPage }

    private static let sentences = [
        [], ["Really delete?"], ["Really delete?", "This cannot be undone."], ["Alice will be deleted.", "This cannot be undone."],
        ["Confirm", "Alice will be deleted.", "This cannot be undone."], ["Need help?", "Alice will be deleted.", "This cannot be undone.", "Learn more"],
    ]
    /// In the group of the button, and one beside each name.
    private static let popUps: [(String, String)?] = [nil, ("Account", "Savings"), ("Amount", "60000")]
    private static let fields: [[(String, String)]] = [
        [], [("Reason", "old")], [("Reason", "old"), ("Amount", "fifty")], [("To", "Kim"), ("Bank", "First"), ("Memo", "lunch"), ("Amount", "fifty")],
        [("To", "110-234"), ("Phone", "010"), ("Zip", "04524"), ("Amount", "50000"), ("Total", "50100")],
        [("To", "Kim"), ("Bank", "First"), ("Memo", ""), ("Date", "today")],
    ]

    @Test(arguments: Container.allCases, Name.allCases) func theNameIsShownAsBefore(container: Container, name: Name) throws {
        var changed = 0, layouts = 0
        for hanging in Hanging.allCases {
            for sentences in Self.sentences {
                for fields in Self.fields {
                    for (hasForm, popUp) in [false, true].flatMap({ hasForm in Self.popUps.map { (hasForm, $0) } }) {
                        let harness = Harness(), app = harness.app
                        build(container, name, hanging, sentences, fields, popUp, hasForm: hasForm, in: app)
                        let outline = TreeOutline(try harness.driver.readTree(FakeApp.element(FakeApp.root)))
                        let target = try #require(outline.nodes.lastIndex { $0.content.label == "Send" })
                        let isOutsideOfWeb = ![.pageTable, .pageList, .pageGroups].contains(container)
                        for values in [false, true] {
                            let old = outline.oldShown(around: target, isOutsideOfWeb: isOutsideOfWeb, values: values)
                            let new = outline.shown(around: target, isOutsideOfWeb: isOutsideOfWeb, values: values).surroundings
                            layouts += 1
                            if new.texts != old.texts { changed += 1 }
                            check(new, old, "\(hanging) \(sentences) \(fields.map(\.0)) \(hasForm) \(popUp?.0 ?? "") \(values): \(old.texts ?? []) -> \(new.texts ?? [])")
                        }
                    }
                }
            }
        }
        // Otherwise nothing was tested.
        #expect(changed > 0 && changed < layouts)
    }

    private func check(_ new: Surroundings, _ old: Surroundings, _ layout: String) {
        guard let was = old.texts, let now = new.texts else {
            #expect(old == new, "\(layout)")
            return
        }
        let lost = was.filter { !now.contains($0) }, gained = now.filter { !was.contains($0) }
        #expect(lost.allSatisfy { $0.contains(": ") && !$0.contains("Alice") }, "\(layout)")
        #expect(gained.allSatisfy { $0.hasPrefix("Amount: ") || $0.hasPrefix("Total: ") || $0 == "Account: Savings" }, "\(layout)")
        #expect(!now.contains { $0.contains("Role") && $0.contains("Carol") }, "\(layout)")
        // What is not among the old ones are only pop-up buttons, shown or counted.
        #expect(now.count >= was.count && (was.isEmpty || now.count + new.leftOut >= was.count + old.leftOut), "\(layout)")
    }

    /// Carol, then Alice, and in the second one the button or the dialog with it. In a window there is only Alice.
    private func build(
        _ container: Container, _ name: Name, _ hanging: Hanging, _ sentences: [String], _ fields: [(String, String)],
        _ popUp: (String, String)?, hasForm: Bool, in app: FakeApp
    ) {
        var root = FakeApp.root
        if [.pageTable, .pageList, .pageGroups].contains(container) {
            app.add(7, "AXWebArea")
            root = 7
        }
        if hasForm {
            app.add(400, "AXGroup", to: root)
            for (id, field) in [("Name", "Bob"), ("Amount", "7"), ("Memo", "Bob")].enumerated() {
                app.add(Int32(401 + id), "AXTextField", label: field.0, value: .text(field.1), to: 400)
            }
        }
        let isTable = container == .table || container == .pageTable, isList = container == .list || container == .pageList
        app.add(8, isTable ? "AXTable" : isList ? "AXList" : "AXGroup", to: root)
        var place = Int32(8)
        for (item, who) in container == .window ? [(Int32(200), "Alice")] : [(100, "Carol"), (200, "Alice")] {
            app.add(item, isTable ? "AXRow" : "AXGroup", label: name == .title ? who : nil, to: 8)
            if name == .text { app.add(item + 1, "AXStaticText", value: .text(who), to: item) }
            if name == .field { app.add(item + 1, "AXTextField", label: "Name", value: .text(who), to: item) }
            app.add(item + 2, "AXStaticText", value: .text("open since \(who == "Alice" ? "May" : "June")"), to: item)
            app.addButton(item + 3, "More", to: item)
            if who == "Carol", popUp != nil { app.add(item + 4, "AXPopUpButton", label: "Role", value: .text("Carol"), to: item) }
            if who == "Carol", container == .unlikeGroups { app.addButton(item + 5, "Invite", to: item) }
            place = item
        }
        if hanging != .nothing {
            app.add(300, [Hanging.popover: "AXPopover", .sheet: "AXSheet"][hanging] ?? "AXGroup", to: place) {
                if hanging == .dialogOfAPage { $0.attributes.subrole = "AXApplicationDialog" }
            }
            place = 300
        }
        for (id, text) in sentences.enumerated() { app.add(Int32(301 + id), "AXStaticText", value: .text(text), to: place) }
        for (id, field) in fields.enumerated() {
            app.add(Int32(311 + id), "AXTextField", label: field.0, value: field.1.isEmpty ? nil : .text(field.1), to: place)
        }
        if let popUp { app.add(320, "AXPopUpButton", label: popUp.0, value: .text(popUp.1), to: place) }
        app.addButton(330, "Send", to: place)
    }
}
