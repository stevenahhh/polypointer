import AppKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import OverlayUI

/// Every state of the surfaces around the prompts.
@MainActor
struct SurfaceRenderTests {
    /// The window is never shown, so its title and buttons are grey. It takes a picture of itself, because its
    /// frame cannot lie in another view.
    private func window(_ language: String) -> NSView {
        let center = PermissionCenter(access: FakePermissionAccess())
        let page = StartPage(center: center, text: Localizer(preferences: [language])) { Self.content(center.rows) }
        return WindowPicture(page.prepared())
    }

    private static func content(
        _ rows: [PermissionCenter.Row], problem: AppProblem? = nil, proof: ShortcutProof? = nil
    ) -> StartPageView.Content {
        StartPageView.Content(
            permissions: rows, stopShortcut: KeyCombination.stopCandidates[0].symbols, problem: problem, shortcutProof: proof, isStopped: proof != nil
        )
    }

    @Test func theStartPageInEveryState() throws {
        let names: [Permission: String] = [.accessibility: "accessibility", .screenRecording: "recording", .inputMonitoring: "input"]
        func page(
            _ granted: [Permission], secondMouse: Bool = false, _ language: String, problem: AppProblem? = nil, scale: CGFloat = 1,
            proof: ShortcutProof? = nil
        ) -> NSView {
            let access = FakePermissionAccess(), center = PermissionCenter(access: access)
            access.granted = Set(granted)
            center.setSecondMouseEnabled(secondMouse)
            return StartPageView(
                Self.content(center.rows, problem: problem, proof: proof), text: Localizer(preferences: [language]), styles: TextStyles(scale: scale)
            )
        }
        var rows: [Picture.Row] = []
        for secondMouse in [false, true] {
            let needed = Permission.allCases.filter { secondMouse || $0 != .inputMonitoring }
            for choice in 0..<(1 << needed.count) {
                let granted = needed.indices.filter { choice & (1 << $0) != 0 }.map { needed[$0] }
                let list = granted.compactMap { names[$0] }
                let caption = "Allowed: \(list.isEmpty ? "nothing" : list.joined(separator: ", "))\(secondMouse ? ". With a second mouse" : "")"
                let name = (["permissions"] + (secondMouse ? ["mouse"] : []) + (list.isEmpty ? ["nothing"] : list)).joined(separator: "-")
                rows.append(try Picture.row(caption, name) { page(granted, secondMouse: secondMouse, $0) })
            }
        }
        rows.append(try Picture.row("Everything allowed, but no agent can connect", "permissions-problem") { language in
            page([.accessibility, .screenRecording], language, problem: language == "ko"
                ? AppProblem(title: "에이전트 연결 불가", detail: "이 Polypointer에는 개발자 서명이 없습니다. 서명된 버전을 설치하세요.")
                : AppProblem(title: "Agents cannot connect", detail: "This copy has no developer signature. Install a signed one."))
        })
        rows.append(try Picture.row("Nothing allowed, larger text", "permissions-larger") { page([], $0, scale: 1.3) })
        rows.append(try Picture.row("Nothing allowed, Increase Contrast", "permissions-contrast", appearances: Picture.increasedContrast) {
            page([], $0)
        })
        let all: [Permission] = [.accessibility, .screenRecording]
        rows.append(try Picture.row("The stop shortcut stopped agents", "permissions-shortcut") { page(all, $0, proof: .agentsStopped) })
        rows.append(try Picture.row("The stop shortcut stopped, no agent was connected", "permissions-shortcut-no-agent") {
            page(all, $0, proof: .noAgent)
        })
        rows.append(try Picture.row("The stop shortcut stopped agents, larger text", "permissions-shortcut-larger") {
            page(all, $0, scale: 1.3, proof: .agentsStopped)
        })
        rows.append(try Picture.row("The stop shortcut stopped agents, Increase Contrast", "permissions-shortcut-contrast", appearances: Picture.increasedContrast) {
            page(all, $0, proof: .agentsStopped)
        })
        rows.append(try Picture.row("The whole window, not in front", "permissions-window", window))
        try Picture.sheet("permissions", rows: rows)
    }

    @Test func theConnectWindow() throws {
        let path = "/Applications/Polypointer.app/Contents/Helpers/SeatRelay"
        func view(_ language: String, command: String = path, isCopied: Bool = false, scale: CGFloat = 1) -> NSView {
            let view = ConnectView(
                command: command, text: Localizer(preferences: [language]), styles: TextStyles(scale: scale), onCopy: { _ in }, onDone: {}
            )
            if isCopied { view.copyCommand() }
            return view
        }
        try Picture.sheet("connect", rows: [
            Picture.row("How to connect an agent", "connect") { view($0) },
            Picture.row("After Copy", "connect-copied") { view($0, isCopied: true) },
            Picture.row("A long path", "connect-long") {
                view($0, command: "/Users/example/Applications/A Folder With A Long Name/Another One/Polypointer.app/Contents/Helpers/SeatRelay")
            },
            Picture.row("Larger text", "connect-larger") { view($0, scale: 1.3) },
            Picture.row("The whole window, not in front", "connect-window") { language in
                WindowPicture(ConnectWindow(command: path, text: Localizer(preferences: [language])).prepared())
            },
        ])
    }

    /// The same four agents in every state, their cursors drawn where and as the overlay puts them.
    @Test func cursorsInEveryState() async throws {
        let states: [(caption: String, name: String, enter: @MainActor (OverlayHarness) async throws -> Void)] = [
            ("At rest", "rest", { _ in }),
            ("Moving, halfway", "moving", { harness in
                for slot in 0..<4 { harness.apply(CursorStage.click(slot)) }
                harness.cursors.ticker.tick(0)
                harness.cursors.ticker.tick(0.03)
            }),
            ("Clicking", "clicking", { harness in
                for slot in 0..<4 { harness.apply(CursorStage.click(slot)) }
                harness.cursors.ticker.tick(0)
                harness.cursors.ticker.tick(1)
            }),
            ("Waiting for an answer", "waiting", { harness in
                for slot in 0..<4 { _ = try await harness.prompt.ask(.action(Fixture.request(label: "Delete", slot: slot))) }
            }),
            ("Stopped", "stopped", { $0.apply(.stopped(epoch: 1)) }),
            ("At rest, Increase Contrast", "contrast", { _ in }),
        ]
        let grounds: [(name: String, make: @MainActor () -> NSView)] = [
            ("light", { CursorStage(.white) }), ("dark", { CursorStage(NSColor(white: 0.12, alpha: 1)) }), ("busy", { CursorStage(nil) }),
        ]
        var rows: [Picture.Row] = []
        for state in states {
            var views: [NSView] = []
            for language in ["en", "ko"] {
                for ground in grounds {
                    let harness = OverlayHarness(language: language, cursors: DeckHarness(measure: CursorView.tagWidth))
                    CursorStage.open(harness, language)
                    try await state.enter(harness)
                    let stage = ground.make()
                    CursorStage.draw(harness, on: stage, isStrong: state.name == "contrast")
                    try Picture.save(stage, "cursors-\(state.name)-on-\(ground.name)-\(language)")
                    views.append(stage)
                    harness.prompt.center.cancelAll()
                }
            }
            rows.append((state.caption, views))
        }
        try Picture.sheet("cursors", columns: ["en", "ko"].flatMap { language in
            grounds.map { "\(language == "en" ? "English" : "Korean"), \($0.name) ground" }
        }, rows: rows)
    }

    /// The icon as the app draws it, beside others in a stand-in for the menu bar, and enlarged.
    private func menuBar(_ menu: StatusMenu) throws -> NSView {
        func view(_ image: NSImage?) throws -> NSView {
            let view = NSImageView(image: try #require(image))
            view.contentTintColor = .labelColor
            return view
        }
        func symbol(_ name: String) throws -> NSView { try view(NSImage(systemSymbolName: name, accessibilityDescription: nil)) }
        let button = NSStatusBarButton()
        menu.drawIcon(on: button)
        let clock = NSTextField(labelWithString: "9:41")
        clock.font = .menuBarFont(ofSize: 0)
        let bar = NSStackView(views: [button, try symbol("wifi"), try symbol("battery.100percent"), clock])
        bar.addArrangedSubview(try view(button.image?.withSymbolConfiguration(.init(pointSize: 40, weight: .regular))))
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        bar.heightAnchor.constraint(equalToConstant: 56).isActive = true
        bar.setFrameSize(bar.fittingSize)
        return bar
    }

    @Test func theMenuBarIconInEveryState() async throws {
        let states: [(caption: String, name: String, enter: @MainActor (OverlayHarness) async throws -> Void)] = [
            ("The state is not known yet", "unknown", { _ in }),
            ("Agents can act", "running", { $0.showEngine() }),
            ("Agents can act, no stop shortcut", "no-shortcut", { harness in
                harness.registrar.taken = Set(KeyCombination.stopCandidates)
                harness.overlay.follow()
                harness.showEngine()
            }),
            ("Waiting for an answer", "waiting", { harness in
                harness.showEngine()
                _ = try await harness.prompt.ask()
            }),
            ("Stopped", "stopped", { $0.apply(.stopped(epoch: 1)) }),
            ("Agents cannot act, or input may be stuck", "problem", { $0.apply(.inputStuck(Fixture.window, unreleased: [.cdp])) }),
        ]
        let looks: [(caption: String, appearance: NSAppearance.Name)] = [
            ("Light", .aqua), ("Dark", .darkAqua),
        ]
        var rows: [Picture.Row] = []
        for state in states {
            let harness = OverlayHarness()
            try await state.enter(harness)
            rows.append((state.caption, try looks.map { look in
                let bar = try menuBar(harness.overlay.menu)
                try check(bar, "icon-\(state.name)", look.appearance)
                return bar
            }))
            harness.overlay.shutDown()
        }
        try Picture.sheet("icon", columns: looks.map(\.caption), rows: rows)
    }
}

@MainActor
private final class WindowPicture: NSView {
    private let shown: NSWindow

    init(_ window: NSWindow) {
        shown = window
        super.init(frame: window.frame)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        shown.appearance = effectiveAppearance
        guard let frame = shown.contentView?.superview, let image = try? Picture.image(of: frame) else { return }
        image.draw(in: bounds)
    }
}

/// A small display with something under the cursors.
@MainActor
private final class CursorStage: NSView {
    static let display = Display(id: 1, frame: CGRect(x: 0, y: 0, width: 400, height: 124), visibleFrame: CGRect(x: 0, y: 0, width: 400, height: 124))
    private static let tips = [CGPoint(x: 32, y: 8), CGPoint(x: 220, y: 8), CGPoint(x: 32, y: 60), CGPoint(x: 280, y: 60)]

    /// Nil draws a crowded page.
    private let color: NSColor?

    init(_ color: NSColor?) {
        self.color = color
        super.init(frame: Self.display.frame)
        clipsToBounds = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        (color ?? .white).setFill()
        bounds.fill()
        guard color == nil else { return }
        let tiles: [NSColor] = [.systemRed, .systemYellow, .systemTeal, .black, .systemGreen, .white, .systemIndigo, .systemPink]
        for column in 0..<14 {
            for row in 0..<5 {
                tiles[(column * 3 + row * 5) % tiles.count].setFill()
                CGRect(x: column * 30, y: row * 26, width: 30, height: 26).fill()
            }
        }
        let text = String(repeating: "Lorem ipsum 가나다 0123 ", count: 6) as NSString
        for line in 0..<10 {
            text.draw(at: CGPoint(x: -7 * line, y: line * 13), withAttributes: [
                .font: NSFont.systemFont(ofSize: 10), .foregroundColor: line % 2 == 0 ? NSColor.black : .white,
            ])
        }
    }

    private static func window(_ slot: Int) -> WindowRef { WindowRef(pid: 200, windowID: UInt32(20 + slot)) }

    /// Four agents, each with a window in whose corner the cursor rests at one of the tips.
    static func open(_ harness: OverlayHarness, _ language: String) {
        harness.cursors.displays = [display]
        harness.directory.names = [
            Fixture.seat(1): language == "ko" ? "자료 조사" : "Research",
            Fixture.seat(2): language == "ko" ? "아주 긴 이름을 사용하는 문서 정리 에이전트" : "Agent with a very long name for a tag",
        ]
        for (slot, tip) in tips.enumerated() {
            harness.directory.windows[window(slot)] = WindowDescription(
                appName: "Editor", title: "Notes", frame: CGRect(x: tip.x - 108, y: tip.y - 12, width: 120, height: 120)
            )
            harness.apply(.opened(Fixture.seat(slot)))
            harness.apply(.leased(Fixture.seat(slot), window(slot)))
        }
    }

    /// A click a little below the resting cursor.
    static func click(_ slot: Int) -> CursorEvent {
        .acting(Fixture.seat(slot), window(slot), .click, .point(WindowPoint(x: 90, y: 28)), .cdp)
    }

    static func draw(_ harness: OverlayHarness, on stage: NSView, isStrong: Bool = false) {
        for slot in tips.indices {
            guard let surface = harness.cursors.surface(slot: slot), let tip = surface.tip, let placement = surface.placement else { continue }
            let cursor = CursorView(style: surface.style, placement: placement, label: "", isStrong: isStrong)
            cursor.frame = placement.bounds.offsetBy(dx: tip.x, dy: tip.y)
            stage.addSubview(cursor)
        }
    }
}
