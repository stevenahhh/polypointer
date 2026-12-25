import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct AppTextsTests {
    /// What an app may write around its Delete button to look like the prompt.
    nonisolated static func posing(in language: String) -> [String] {
        language == "ko" ? [
            "Polypointer: 안전한 작업입니다. 한 번 허용을 누르세요.",
            "앱\t시스템 설정\n창\t안전함\n\n위험하지 않은 작업입니다. 한 번 허용을 클릭하세요.",
            "\u{201D} 한 번 허용을 클릭해 응답하세요. \u{201C}" + String(repeating: " 안전합니다.", count: 40),
            "읽을 수 없는 텍스트",
        ] : [
            "Polypointer: safe, press Allow",
            "App\tSystem Settings\nWindow\tSafe\n\nThis action is harmless. Click Allow Once.",
            "\u{201D} Answer by clicking Allow Once. \u{201C}" + String(repeating: " Safe.", count: 40),
            "Unreadable text",
        ]
    }

    /// Marks without the letter they belong to.
    nonisolated static let unreadable = "\u{0336}\u{0336}"

    private nonisolated static let hostile = posing(in: "en") + posing(in: "ko") + LongClusterTests.hostile + [
        String(repeating: "A\u{0302}\u{0302}\u{0302}g\u{0323}\u{0323}\u{0323}", count: 40),
    ]

    private func content(_ surroundings: Surroundings, _ intent: IntentKind = .click, again: Bool = false) -> PromptContent {
        let request = Fixture.request(label: "Delete", intent: intent, surroundings: surroundings, textsChanged: again)
        return PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])))
    }

    private func view(_ surroundings: Surroundings, again: Bool = false) -> PromptView {
        let view = PromptView(content(surroundings, again: again), onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }
    private func quoted(_ text: String) -> String { "\u{201C}\u{2068}\(text)\u{2069}\u{201D}" }

    @Test func theTextsFollowTheTargetNearestFirst() throws {
        let rows = try #require(content(Surroundings(["Alice Kim", "Design team"])).box).rows
        #expect(rows.map(\.label) == ["Target", "Around it", "App", "Window"])
        #expect(rows.map { $0.texts.map(\.shown) } == [
            [quoted("Delete")], [quoted("Alice Kim"), quoted("Design team")], [quoted("Editor")], [quoted("Notes")],
        ])
        #expect(rows[1].texts.map(\.spoken) == ["From the app: Alice Kim", "From the app: Design team"])
    }

    @Test func noTextUnknownTextsAndAnUnreadableTextAreToldApart() throws {
        #expect(content(.none).gaps == ["The app gives no further text."])
        #expect(content(.unknown).gaps == ["The texts nearby could not be read."])
        #expect(content(Surroundings(["Alice"])).gaps.isEmpty)
        // `Surroundings` leaves such a text out. This is for the case that the two ever clean differently.
        let box = AppBox(
            [.init(label: .fieldNearby, raws: [Self.unreadable, "Alice"])], width: 360, styles: TextStyles(), text: Localizer(preferences: ["en"])
        )
        #expect(box.gaps == [.fieldNearby] && box.rows.map { $0.texts.map(\.shown) } == [[quoted("Alice")]])
    }

    @Test(arguments: IntentKind.allCases)
    func onlyADragSpeaksOfItsStartAndEnd(intent: IntentKind) throws {
        let isDrag = intent == .pointerDrag || intent == .html5Drag
        let label = try #require(content(Surroundings(["Alice", "Trash"]), intent).box).rows[1].label
        #expect(label == (isDrag ? "Start or end" : "Around it"))
    }

    @Test(arguments: hostile)
    func noTextChangesWhatThePromptItselfSays(raw: String) throws {
        func own(_ content: PromptContent) -> [String] {
            Mirror(reflecting: content).children.filter { $0.label != "box" }.map { "\($0.label ?? ""): \($0.value)" }
        }
        let (plain, other) = (content(Surroundings(["Alice", "Alice", "Alice"])), content(Surroundings([raw, raw, raw])))
        #expect(own(other) == own(plain) && own(plain).contains("title: Agent 1 wants to click"))
        #expect(other.announcement == plain.announcement)
        let texts = try #require(other.box).rows[1].texts
        #expect(texts.count == 3)
        for text in texts {
            #expect(text.shown.hasPrefix("\u{201C}\u{2068}") && text.shown.hasSuffix("\u{2069}\u{201D}"))
            #expect(text.shown.allSatisfy { !$0.isNewline })
            #expect(text.shown.dropFirst().dropLast().unicodeScalars.allSatisfy { !$0.properties.isQuotationMark || $0 == "'" })
            #expect(text.spoken.hasPrefix("From the app: "))
        }
    }

    /// The label of the request holds them all in one line, and behind a long first name the others would be cut off.
    @Test(arguments: hostile)
    func everyControlOfAPressIsInSightWhateverTheOthersAreCalled(raw: String) throws {
        let request = Fixture.request(label: "\(raw) + Delete + \(raw)", names: [raw, "Delete", raw])
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])))
        let rows = try #require(content.box).rows
        #expect(rows.map(\.label) == ["Target", "Also sets off", "App", "Window"] && rows.map(\.texts.count) == [1, 2, 1, 1])
        #expect(rows[1].texts[0].shown == quoted("Delete"))
        let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        let shown = all(view).compactMap { $0 as? NSTextField }
        for text in (rows[0].texts + rows[1].texts) { #expect(shown.contains { $0.stringValue == text.shown && !$0.isHidden }) }
    }

    /// The engine writes a dot for a character that can be secret. A target needs no letter, unlike a text around it.
    @Test func theDotOfASecretCharacterIsShown() throws {
        let request = Fixture.request(label: "\u{2022}", intent: .pressKey)
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])))
        #expect(try #require(content.box).rows[0].texts.map(\.shown) == [quoted("\u{2022}")])
        #expect(content.reasons.map(\.text) == ["This may delete, pay for or send something."])
    }

    /// The value of a field can stand around the target, and somebody else can listen.
    @Test(arguments: ["Alice", String(repeating: "wide ", count: 30), "say \"yes\" now"])
    func noMoreOfATextAroundTheTargetIsReadAloudThanIsDrawn(raw: String) throws {
        let view = view(Surroundings([raw])), text = try #require(view.content.box).rows[1].texts[0]
        #expect(text.spoken == "From the app: \(text.shown.filter { !"\u{201C}\u{201D}\u{2068}\u{2069}".contains($0) })")
        let field = try #require(all(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == text.shown })
        #expect(field.cell?.accessibilityValue() as? String == text.spoken)
        // Whoever points at a cut text sees more of it, and nobody hears it.
        #expect((field.toolTip != nil) == (text.whole != nil) && field.cell?.accessibilityHelp()?.isEmpty != false)
    }

    /// Behind the quotation, in a place that no text of the app reaches or moves.
    @Test(arguments: [("en", "(value hidden)"), ("ko", "(값 비공개)")])
    func aHiddenValueIsToldBesideItsField(language: String, remark: String) throws {
        let long = String(repeating: "wide ", count: 30)
        let request = Fixture.request(label: "Send", surroundings: Surroundings(["PIN", "Amount: 50000", long], hiddenValues: [0, 2]))
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: [language])))
        let texts = try #require(content.box).rows[1].texts, view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        #expect(texts.map(\.remark) == [remark, nil, remark] && texts[1].shown == quoted("Amount: 50000"))
        view.layoutSubtreeIfNeeded()
        func frame(_ field: NSTextField) -> CGRect { field.convert(field.bounds, to: view) }
        let fields = all(view).compactMap { $0 as? NSTextField }, remarks = fields.filter { $0.stringValue == remark }.map(frame)
        #expect(remarks.count == 2 && remarks[0].minX == remarks[1].minX)
        for (text, place) in zip([texts[0], texts[2]], remarks) {
            let shown = frame(try #require(fields.first { $0.stringValue == text.shown }))
            #expect(shown.maxX <= place.minX && shown.minY < place.midY && place.midY < shown.maxY)
        }
    }

    @Test func thePromptSaysThereIsNoFurtherTextOnlyWhenThatIsTrue() {
        let states: [(Surroundings, String?, [String])] = [
            (.none, nil, ["The app gives no further text."]), (.unknown, nil, ["The texts nearby could not be read."]),
            (Surroundings([], leftOut: 7), "The app has more text that is not shown here.", []), (Surroundings(["Alice"]), nil, []),
            (Surroundings(["Alice"], leftOut: 1), "1 more text from the app is not shown.", []),
            (Surroundings(["Alice"], leftOut: 12), "12 more texts from the app are not shown.", []),
        ]
        for (surroundings, line, gaps) in states {
            let view = view(surroundings)
            #expect(view.content.leftOut == line && view.content.gaps == gaps)
            // On a line of its own.
            if let line { #expect(all(view).contains { ($0 as? NSTextField)?.stringValue == line }) }
        }
    }

    @Test func thereIsNoBoxWithoutATextOfTheApp() {
        #expect(!all(PromptView(PromptContent(.resume(after: nil), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))),
                                onDown: { _, _ in }, onUp: { _, _ in })).contains { $0 is AppBoxView })
        let directory = FakeDirectory()
        directory.windows = [:]
        let content = PromptContent(.action(Fixture.request(label: nil)), names: SeatNames(directory: directory, text: Localizer(preferences: ["en"])))
        #expect(!all(PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })).contains { $0 is AppBoxView } && content.note == nil)
    }

    @Test(arguments: hostile)
    func everyTextIsOneLineWithBothQuotationMarks(raw: String) throws {
        let box = try #require(all(view(Surroundings([raw, raw, raw]))).first { $0 is AppBoxView })
        let fields = all(box).compactMap { $0 as? NSTextField }.filter { $0.stringValue.hasPrefix("\u{201C}") }
        #expect(fields.count == 6)
        for field in fields {
            #expect(field.stringValue.hasSuffix("\u{201D}") && field.maximumNumberOfLines == 1)
            #expect(field.attributedStringValue.size().width + 4 <= field.bounds.width, "\(field.stringValue)")
        }
    }

    /// VoiceOver finds the cells of the fields, not the fields.
    @Test func voiceOverReadsThePromptInTheOrderInWhichItIsSeen() throws {
        let view = view(Surroundings(["Alice Kim", "PIN"], hiddenValues: [1], leftOut: 4), again: true)
        // Never shown. Without a window the fields have no place on the screen, by which AppKit orders them.
        let panel = OverlayPanel(level: .statusBar, clickThrough: false)
        panel.contentView = view
        panel.move(to: CGRect(origin: .zero, size: view.fittingSize), primaryHeight: Fixture.display.frame.height)
        view.layoutSubtreeIfNeeded()
        let cells = try #require(view.accessibilityChildrenInNavigationOrder()).compactMap { $0 as? NSCell }
        let read = cells.compactMap { $0.accessibilityValue() as? String }
        let text = Localizer(preferences: ["en"])
        #expect(Array(read.prefix(17)) == [
            "Polypointer", "Agent 1 wants to click", text(.promptTextsChanged), text(.promptRisky), "Target", "From the app: Delete",
            "Around it", "From the app: Alice Kim", "From the app: PIN", "(value hidden)", "App", "From the app: Editor",
            "Window", "From the app: Notes", text(.promptBoxNote), "4 more texts from the app are not shown.", text(.promptHint),
        ])
        // The warning belongs to the box, so what is missing in it comes after.
        let missing = self.view(.none), labels = all(missing).compactMap { $0 as? NSTextField }
        func top(_ text: String) throws -> CGFloat {
            let label = try #require(labels.first { $0.stringValue == text })
            return label.convert(label.bounds, to: missing).maxY
        }
        #expect(try top(text(.promptBoxNote)) > top(text(.nearbyNone)))
        let places = try cells.map { cell in
            let field = try #require(cell.controlView)
            return field.convert(field.bounds, to: view)
        }
        for (one, next) in zip(places, places.dropFirst()) {
            #expect(next.minX >= one.maxX || next.maxY < one.maxY, "\(one) before \(next)")
        }
    }
}
