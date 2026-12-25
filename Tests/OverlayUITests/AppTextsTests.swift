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

    private func nearby(_ surroundings: Surroundings, _ intent: IntentKind = .click) throws -> AppTexts {
        try #require(content(surroundings, intent).rows[2].nearby)
    }

    private func view(_ surroundings: Surroundings, again: Bool = false) -> PromptView {
        let view = PromptView(content(surroundings, again: again), onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }
    private func quoted(_ text: String) -> String { "\u{201C}\u{2068}\(text)\u{2069}\u{201D}" }

    @Test func theTextsFollowTheTargetNearestFirst() throws {
        let content = content(Surroundings(["Alice Kim", "Design team"]))
        #expect(content.rows.map(\.label) == ["Agent", "Action", "Target", "App", "Window"])
        #expect(content.rows.map { $0.nearby != nil } == [false, false, true, false, false])
        let nearby = try #require(content.rows[2].nearby)
        #expect(nearby.label == "What the app shows around the target")
        #expect(nearby.lines.map(\.shown) == [quoted("Alice Kim"), quoted("Design team")])
        #expect(nearby.lines.map(\.spoken) == ["From the app: Alice Kim", "From the app: Design team"])
    }

    @Test(arguments: ["Alice", String(repeating: "wide ", count: 30), "say \"yes\" now"])
    func whatIsSpokenIsWhatIsDrawn(raw: String) throws {
        let line = try #require(try nearby(Surroundings([raw])).lines.first)
        let drawn = line.shown.filter { !"\u{201C}\u{201D}\u{2068}\u{2069}".contains($0) }
        #expect(line.spoken == "From the app: \(drawn)")
    }

    @Test func noTextUnknownTextsAndAnUnreadableTextAreToldApart() throws {
        let (none, unknown) = (try nearby(.none), try nearby(.unknown))
        #expect(none.label == "The app gives no further text." && none.lines.isEmpty)
        #expect(unknown.label == "The texts around the target could not be read." && unknown.lines.isEmpty)
        // `Surroundings` leaves such a text out. The line is for the case that the two ever clean differently.
        let lines = [Self.unreadable, "Alice"].map { AppTexts.Line($0, text: Localizer(preferences: ["en"])) }
        #expect(lines.map(\.shown) == ["Unreadable text", quoted("Alice")])
        #expect(lines.map(\.spoken) == ["Unreadable text", "From the app: Alice"])
        #expect(lines.map(\.isQuote) == [false, true])
    }

    @Test(arguments: [("en", "(value hidden)", "(12 more not shown)"), ("ko", "(값 비공개)", "(외 12개 생략)")])
    func whatIsHiddenOrLeftOutIsSaidAfterTheQuote(language: String, hidden: String, more: String) throws {
        let long = String(repeating: "wide ", count: 30)
        let request = Fixture.request(label: "Send", surroundings: Surroundings(["Amount: 50000", long + "PIN"], hiddenValues: [1], leftOut: 12))
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: [language])))
        let lines = try #require(content.rows[2].nearby).lines
        #expect(lines[0].shown == quoted("Amount: 50000"))
        #expect(lines[1].shown.hasSuffix("\u{2069}\u{201D} \(hidden) \(more)") && lines[1].spoken.hasSuffix(" \(hidden) \(more)"))
        let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        let ground = try #require(all(view).first { $0 is QuoteGround })
        for label in all(ground).compactMap({ $0 as? NSTextField }) {
            #expect(label.attributedStringValue.size().width + 4 <= label.bounds.width, "\(label.stringValue)")
        }
    }

    @Test func thePromptSaysThereIsNoFurtherTextOnlyWhenThatIsTrue() throws {
        #expect(try nearby(.none).label == "The app gives no further text.")
        #expect(try nearby(Surroundings([], leftOut: 1)).label == "The app has more text that is not shown here.")
    }

    @Test(arguments: IntentKind.allCases)
    func onlyADragSpeaksOfItsStartAndEnd(intent: IntentKind) throws {
        let isDrag = intent == .pointerDrag || intent == .html5Drag
        let label = try nearby(Surroundings(["Alice", "Trash"]), intent).label
        #expect(label == (isDrag ? "What the app shows around the start or the end" : "What the app shows around the target"))
    }

    @Test(arguments: hostile)
    func noTextChangesWhatThePromptItselfSays(raw: String) throws {
        func own(_ content: PromptContent) -> [String] {
            Mirror(reflecting: content).children.filter { $0.label != "rows" }.map { "\($0.label ?? ""): \($0.value)" }
        }
        let (plain, other) = (content(.none), content(Surroundings([raw, raw, raw])))
        #expect(own(other) == own(plain) && own(plain).contains("title: Allow this action?"))
        #expect(other.announcement == plain.announcement)
        #expect(other.rows.map { [$0.label, $0.value] } == plain.rows.map { [$0.label, $0.value] })
        let lines = try #require(other.rows[2].nearby).lines
        #expect(lines.count == 3)
        for line in lines {
            #expect(line.isQuote && line.shown.hasPrefix("\u{201C}\u{2068}") && line.shown.hasSuffix("\u{2069}\u{201D}"))
            #expect(line.shown.allSatisfy { !$0.isNewline })
            #expect(line.shown.dropFirst().dropLast().unicodeScalars.allSatisfy { !$0.properties.isQuotationMark || $0 == "'" })
            #expect(line.spoken.hasPrefix("From the app: "))
        }
    }

    @Test func onlyWordsOfTheAppStandOnTheGround() throws {
        let texts = Surroundings(Self.posing(in: "en"))
        let grounds = all(view(texts)).compactMap { $0 as? QuoteGround }
        #expect(grounds.count == 1)
        let shown = all(try #require(grounds.first)).compactMap { ($0 as? NSTextField)?.stringValue }
        #expect(shown == (try nearby(texts).lines.map(\.shown)))
        for texts in [Surroundings.none, .unknown] { #expect(!all(view(texts)).contains { $0 is QuoteGround }) }
    }

    @Test(arguments: hostile)
    func everyTextIsOneLineWithBothQuotationMarks(raw: String) throws {
        let ground = try #require(all(view(Surroundings([raw, raw, raw]))).first { $0 is QuoteGround })
        let labels = all(ground).compactMap { $0 as? NSTextField }
        #expect(labels.count == 3)
        for label in labels {
            #expect(label.attributedStringValue.size().width + 4 <= label.bounds.width, "\(label.stringValue)")
            #expect(label.bounds.height <= 20)
        }
    }

    /// Pixel by pixel against the same prompt with harmless texts, so the buttons have not moved either.
    @Test(arguments: hostile)
    func noTextChangesThePictureOutsideItsGround(raw: String) throws {
        func surrounding(_ texts: [String]) throws -> Data {
            let view = view(Surroundings(texts))
            let ground = try #require(all(view).first { $0 is QuoteGround })
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
            NSColor.black.setFill()
            ground.convert(ground.bounds, to: view).fill()
            return Data(bytes: try #require(image.bitmapData), count: image.bytesPerPlane)
        }
        #expect(try surrounding([raw, raw, raw]) == surrounding(["Alice", "Alice", "Alice"]))
    }

    /// VoiceOver finds the cells of the fields, not the fields.
    @Test func voiceOverReadsThePromptInTheOrderInWhichItIsSeen() throws {
        let view = view(Surroundings(["Alice Kim", "Design team"]), again: true)
        // Never shown. Without a window the fields have no place on the screen, by which AppKit orders them.
        let panel = OverlayPanel(level: .statusBar, clickThrough: false)
        panel.contentView = view
        panel.move(to: CGRect(origin: .zero, size: view.fittingSize), primaryHeight: Fixture.display.frame.height)
        view.layoutSubtreeIfNeeded()
        let cells = try #require(view.accessibilityChildrenInNavigationOrder()).compactMap { $0 as? NSCell }
        let read = cells.compactMap { $0.accessibilityValue() as? String }
        let reason = Localizer(preferences: ["en"])(.promptTextsChanged)
        #expect(Array(read.prefix(15)) == [
            "Allow this action?", reason, "Agent", "Agent 1", "Action", "Click", "Target", "Delete",
            "What the app shows around the target", "From the app: Alice Kim", "From the app: Design team",
            "App", "Editor", "Window", "Notes",
        ])
        let places = try cells.map { cell in
            let field = try #require(cell.controlView)
            return field.convert(field.bounds, to: view)
        }
        for (one, next) in zip(places, places.dropFirst()) {
            #expect(next.minX >= one.maxX || next.maxY < one.maxY, "\(one) before \(next)")
        }
    }
}
