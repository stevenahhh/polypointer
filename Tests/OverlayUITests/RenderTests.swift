import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// Lays views out without a window. Set `POLY_RENDER_DIR` to also save them as images.
@MainActor
struct RenderTests {
    private static let longKorean = "2026년 하반기 고객사 제안서 최종 검토본 및 부서별 예산 집행 내역 정리 문서 (홍길동 수정, 재무팀 확인 요청)"

    private func names(_ language: String, long: Bool) -> SeatNames {
        let directory = FakeDirectory()
        if long {
            directory.names[Fixture.seat(0)] = "아주 긴 이름을 사용하는 문서 정리 에이전트"
            directory.windows[Fixture.window] = WindowDescription(appName: "한글과 문서 편집기", title: Self.longKorean, frame: .zero)
        }
        return SeatNames(directory: directory, text: Localizer(preferences: [language]))
    }

    private func check(_ view: NSView, _ name: String, _ appearance: NSAppearance.Name) throws {
        view.appearance = NSAppearance(named: appearance)
        view.layoutSubtreeIfNeeded()
        func inspect(_ parent: NSView) throws {
            for child in parent.subviews {
                #expect(view.bounds.insetBy(dx: -1, dy: -1).contains(child.convert(child.bounds, to: view)), "\(name): \(child)")
                if let label = child as? NSTextField {
                    let font = try #require(label.font)
                    let shortest = min(label.stringValue.count, 3)
                    #expect(label.bounds.width >= CGFloat(shortest) * font.pointSize / 4, "\(name) collapsed: \(label.stringValue)")
                    let needed = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                    #expect(label.bounds.height + 1 >= needed, "\(name) cuts off: \(label.stringValue)")
                }
                if !(child is NSControl) { try inspect(child) }
            }
        }
        try inspect(view)

        guard let folder = ProcessInfo.processInfo.environment["POLY_RENDER_DIR"] else { return }
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: folder).appending(path: "\(name)-\(appearance == .aqua ? "light" : "dark").png"))
    }

    @Test(arguments: ["en", "ko"], [NSAppearance.Name.aqua, .darkAqua])
    func promptsFitTheirText(language: String, appearance: NSAppearance.Name) throws {
        let path = "/Applications/Example Terminal.app/Contents/MacOS/Terminal"
        let team = ProgramSigner.team(identifier: "com.example.terminal", team: "ABCDE12345")
        let takeover = ConfirmationRequest(
            seat: Fixture.seat(0), window: Fixture.window, intent: .pointerDrag, reason: .pointerTakeover, label: Self.longKorean
        )
        let cases: [(String, PromptSubject, Bool)] = [
            ("action", .action(Fixture.request), false), ("long", .action(takeover), true),
            ("unbroken", .action(Fixture.request(label: String(repeating: "W", count: 500))), false),
            ("apple", .newApp(Fixture.app(.apple(identifier: "com.apple.Terminal"), name: "Terminal", path: path)), false),
            ("team", .newApp(Fixture.app(team, name: "Terminal", path: path)), false),
            ("unproven", .newApp(Fixture.app(.unproven, name: "Terminal", path: path)), false), ("resume", .resume, false),
        ]
        for (name, subject, long) in cases {
            let content = PromptContent(subject, names: names(language, long: long))
            try check(PromptView(content, onDown: { _, _ in }, onUp: { _, _ in }), "prompt-\(name)-\(language)", appearance)
        }
    }

    @Test(arguments: ["en", "ko"], [NSAppearance.Name.aqua, .darkAqua])
    func promptsShowWhatTheAppWritesAroundTheTarget(language: String, appearance: NSAppearance.Name) throws {
        let label = language == "ko" ? "삭제" : "Delete"
        let typical = language == "ko" ? ["홍길동", "디자인팀", "2026년 하반기 제안서"] : ["Alice Kim", "Design team", "Proposal 2026"]
        func request(_ texts: Surroundings) -> ConfirmationRequest { Fixture.request(label: label, surroundings: texts) }
        let cases: [(String, ConfirmationRequest)] = [
            ("typical", request(Surroundings(typical))), ("empty", request(.none)),
            ("again", Fixture.request(label: label, surroundings: Surroundings(typical), textsChanged: true)),
            ("several", Fixture.request(
                label: label, names: language == "ko" ? ["저장", "계정 삭제", "모두에게 전송"] : ["Save", "Delete account", "Send to everyone"],
                surroundings: Surroundings(typical)
            )),
            ("unreadable", request(Surroundings([AppTextsTests.unreadable] + typical))),
            ("hostile", request(Surroundings(AppTextsTests.posing(in: language)))),
            ("long", request(Surroundings([Self.longKorean, String(repeating: "W", count: 500), LongClusterTests.hostile[3]]))),
            ("drag", Fixture.request(label: label, intent: .pointerDrag, reason: .pointerTakeover, surroundings: Surroundings(typical))),
            ("unknown", Fixture.request(label: label, intent: .pointerDrag, reason: .pointerTakeover, surroundings: .unknown)),
        ]
        for (name, request) in cases {
            let content = PromptContent(.action(request), names: names(language, long: false))
            try check(PromptView(content, onDown: { _, _ in }, onUp: { _, _ in }), "prompt-nearby-\(name)-\(language)", appearance)
        }
    }

    @Test(arguments: LongClusterTests.hostile, ["en", "ko"])
    func noTextPushesTheButtonsOffTheSmallestDisplay(raw: String, language: String) throws {
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = raw
        directory.windows[Fixture.window] = WindowDescription(appName: raw, title: raw, frame: .zero)
        let names = SeatNames(directory: directory, text: Localizer(preferences: [language]))
        func takeover(again: Bool, names: [String] = []) -> PromptSubject {
            .action(Fixture.request(
                label: raw, names: names, intent: names.isEmpty ? .pointerDrag : .click, reason: .pointerTakeover,
                surroundings: Surroundings([raw, raw, raw]), textsChanged: again
            ))
        }
        let app = PromptSubject.newApp(Fixture.app(.team(identifier: raw, team: raw), name: raw, path: raw))
        let several = takeover(again: true, names: [raw, raw, raw])
        for (kind, subject) in [("action", takeover(again: false)), ("again", takeover(again: true)), ("several", several), ("app", app)] {
            let view = PromptView(PromptContent(subject, names: names), onDown: { _, _ in }, onUp: { _, _ in })
            let frame = PromptContent.frame(size: view.fittingSize, on: Fixture.smallestDisplay)
            #expect(Fixture.smallestDisplay.visibleFrame.insetBy(dx: 16, dy: 16).contains(frame), "\(frame)")
            let index = try #require(LongClusterTests.hostile.firstIndex(of: raw))
            try check(view, "prompt-hostile\(index)-\(kind)-\(language)", .aqua)
        }
    }

    private func labels(_ parent: NSView) -> [NSTextField] {
        parent.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? labels($0) }
    }

    @Test func whatAProgramClaimsIsDrawnWeakerThanWhoSignedIt() throws {
        let app = Fixture.app(.team(identifier: "com.apple.Terminal", team: "EVIL000001"), name: "Terminal", path: "/tmp/tool")
        let content = PromptContent(.newApp(app), names: names("en", long: false))
        let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
        func style(_ value: String) throws -> (weight: CGFloat, color: NSColor) {
            let label = try #require(labels(view).first { $0.stringValue == value })
            let attributes = label.attributedStringValue.attributes(at: 0, effectiveRange: nil)
            let font = try #require(attributes[.font] as? NSFont)
            let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            return (try #require(traits?[.weight] as? CGFloat), try #require(attributes[.foregroundColor] as? NSColor))
        }
        let signer = try style(content.rows[0].value)
        #expect(signer.color == .labelColor)
        for row in content.rows where row.isClaim {
            let claim = try style(row.value)
            #expect(claim.weight < signer.weight, "\(row.label)")
            #expect(claim.color == .secondaryLabelColor, "\(row.label)")
        }
        #expect(content.rows.filter(\.isClaim).count == 2)
    }

    /// The path is already cut in the middle, so the layout must not cut its end off again.
    @Test(arguments: LongClusterTests.hostile + [PathTests.nested, PathTests.wideWords])
    func theLayoutShowsTheEndOfAPath(raw: String) throws {
        for language in ["en", "ko"] {
            let content = PromptContent(.newApp(Fixture.app(.team(identifier: raw, team: "ABCDE12345"), path: raw)), names: names(language, long: false))
            let value = try #require(content.rows.first { !$0.isClaim && $0.label != content.rows[0].label }?.value)
            let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
            try check(view, "prompt-path\(raw.hasSuffix("tool-name") ? "" : "\(raw.unicodeScalars.count)")-\(language)", .aqua)
            let label = try #require(labels(view).first { $0.stringValue == value })
            let whole = label.attributedStringValue.boundingRect(
                with: CGSize(width: label.bounds.width - 4, height: 10_000), options: [.usesLineFragmentOrigin]
            )
            #expect(whole.height <= label.bounds.height + 1, "\(language): \(value)")
        }
    }

    @Test(arguments: ["en", "ko"], [NSAppearance.Name.aqua, .darkAqua])
    func thePermissionPageFitsItsText(language: String, appearance: NSAppearance.Name) throws {
        let access = FakePermissionAccess()
        access.granted = [.accessibility]
        let center = PermissionCenter(access: access)
        center.setSecondMouseEnabled(true)
        let view = PermissionView(rows: center.rows, text: Localizer(preferences: [language])) { _ in }
        try check(view, "permissions-\(language)", appearance)
    }

    /// Four cursors at one point, as they lie on top of each other on screen.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func cursorsAtOnePointAreDrawnApart(appearance: NSAppearance.Name) throws {
        let canvas = NSView(frame: CGRect(x: 0, y: 0, width: 480, height: 140))
        let tip = CGPoint(x: 240, y: 70)
        var tags: [CGRect] = []
        for (slot, name) in ["Agent 1", "문서 정리 에이전트", "아주 긴 이름을 사용하는 문서 정리 에이전트와 친구들", "Agent 4"].enumerated() {
            let style = CursorStyle(slot: slot, name: name)
            let placement = CursorPlacement.choose(at: tip, tagWidth: CursorView.tagWidth(style), on: canvas.bounds, avoiding: tags)
            tags.append(placement.tag.offsetBy(dx: tip.x, dy: tip.y))
            let view = CursorView(style: style, placement: placement, label: "Cursor of \(name)")
            view.frame = Displays.flip(placement.bounds.offsetBy(dx: tip.x, dy: tip.y), primaryHeight: canvas.bounds.height)
            canvas.addSubview(view)
            #expect(view.accessibilityLabel() == "Cursor of \(name)")
        }
        try check(canvas, "cursors", appearance)
    }
}
