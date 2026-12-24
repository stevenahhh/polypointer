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
        try #require(content(surroundings, intent).nearby)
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
        #expect(content.targets.map(\.shown) == [quoted("Delete")])
        let nearby = try #require(content.nearby)
        #expect(nearby.label == "What the app shows around the target")
        #expect(nearby.lines.map(\.shown) == [quoted("Alice Kim"), quoted("Design team")])
        #expect(nearby.lines.map(\.spoken) == ["From the app: Alice Kim", "From the app: Design team"])
    }

    @Test func noTextUnknownTextsAndAnUnreadableTextAreToldApart() throws {
        let (none, unknown) = (try nearby(.none), try nearby(.unknown))
        #expect(none.label == "The app gives no further text." && none.lines.isEmpty)
        #expect(unknown.label == "The texts nearby could not be read." && unknown.lines.isEmpty)
        // `Surroundings` leaves such a text out. The line is for the case that the two ever clean differently.
        let lines = [Self.unreadable, "Alice"].map {
            AppText($0, missing: .nearbyUnreadable, width: 300, font: .systemFont(ofSize: 13), text: Localizer(preferences: ["en"]))
        }
        #expect(lines.map(\.shown) == ["Unreadable text", quoted("Alice")])
        #expect(lines.map(\.spoken) == ["Unreadable text", "From the app: Alice"])
        #expect(lines.map(\.isQuote) == [false, true])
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
            let ofOthers = ["targets", "nearby", "place", "rows"]
            return Mirror(reflecting: content).children.filter { !ofOthers.contains($0.label ?? "") }.map { "\($0.label ?? ""): \($0.value)" }
        }
        let (plain, other) = (content(.none), content(Surroundings([raw, raw, raw])))
        #expect(own(other) == own(plain) && own(plain).contains("title: Agent 1 wants to click"))
        #expect(other.announcement == plain.announcement)
        #expect(other.targets == plain.targets && other.place == plain.place)
        let lines = try #require(other.nearby).lines
        #expect(lines.count == 3)
        for line in lines {
            #expect(line.isQuote && line.shown.hasPrefix("\u{201C}\u{2068}") && line.shown.hasSuffix("\u{2069}\u{201D}"))
            #expect(line.shown.allSatisfy { !$0.isNewline })
            #expect(line.shown.dropFirst().dropLast().unicodeScalars.allSatisfy { !$0.properties.isQuotationMark || $0 == "'" })
            #expect(line.spoken.hasPrefix("From the app: "))
        }
    }

    /// The label holds them all in one line, and behind a long first name the others would be cut off.
    @Test(arguments: hostile)
    func everyControlOfAPressIsInSightWhateverTheOthersAreCalled(raw: String) throws {
        let request = Fixture.request(label: "\(raw) + Delete + \(raw)", names: [raw, "Delete", raw])
        let names = SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))
        let view = PromptView(PromptContent(.action(request), names: names), onDown: { _, _ in }, onUp: { _, _ in })
        view.layoutSubtreeIfNeeded()
        let labels = all(view).compactMap { $0 as? NSTextField }.filter { $0.stringValue.hasPrefix("\u{201C}") }
        #expect(labels.count == 3 && labels.contains { $0.stringValue == quoted("Delete") })
        for label in labels {
            #expect(label.stringValue.hasSuffix("\u{201D}"))
            #expect(label.attributedStringValue.size().width + 4 <= label.bounds.width, "\(label.stringValue)")
            #expect(label.maximumNumberOfLines == 1)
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
        let text = Localizer(preferences: ["en"])
        #expect(Array(read.prefix(11)) == [
            "Polypointer", "Agent 1 wants to click", text(.promptTextsChanged), text(.promptRisky), "From the app: Delete",
            "What the app shows around the target", "From the app: Alice Kim", "From the app: Design team",
            "From the app: Editor, Notes", text(.promptQuoteNote), text(.promptHint),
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
