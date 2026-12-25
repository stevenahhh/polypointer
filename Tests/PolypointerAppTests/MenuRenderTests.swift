import AppKit
@_spi(PermitMint) import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

/// The whole menu in every state, as text and as a drawn stand-in: AppKit draws a menu only on the screen.
@MainActor
struct MenuRenderTests {
    private final class Windows: SeatDirectory {
        func name(of seat: SeatID) -> String? { nil }
        func describe(_ window: WindowRef) -> WindowDescription? {
            WindowDescription(appName: window.windowID == 1 ? "Mail" : "Editor", title: window.windowID == 1 ? "Inbox" : "Notes", frame: .zero)
        }
        func location(of element: ElementRef, in window: WindowRef) -> WindowPoint? { nil }
    }

    @MainActor
    private struct State {
        let caption: String
        var snapshot: EngineSnapshot? = MenuRenderTests.engine()
        /// What the last action of the first agents ended with.
        var outcomes: [ActionReceipt.Outcome] = []
        var unanswered: Set<SeatID> = []
        var waiting: Set<SeatID> = []
        var held: [ConnectionPace.Held] = []
        var answered: [AnsweredApp] = []
        var paused: [PausedApp] = []
        var repeating: Set<SeatID> = []
        var hotKey = StopHotKey.Status.registered(KeyCombination.stopCandidates[0], wanted: KeyCombination.stopCandidates[0])
        var connections = AppMenu.Connections.open
        var missing: [OverlayUI.Permission] = []
        var features = MenuRenderTests.features("go")
        var canAct = true
    }

    private static let agents = (0..<3).map { SeatID(slot: $0, serial: UInt64($0 + 1)) }
    private static let mail = WindowRef(pid: 100, windowID: 1), editor = WindowRef(pid: 200, windowID: 2)

    private static func engine(
        _ seats: [EngineSnapshot.Seat] = [], stopped cause: StopCause? = nil, stuck: [WindowRef: Set<BackendKind>] = [:]
    ) -> EngineSnapshot {
        EngineSnapshot(position: 1, isStopped: cause != nil, stopCause: cause, stopEpoch: cause == nil ? 0 : 1, seats: seats, stuckInput: stuck)
    }

    private static func features(_ verdicts: String..., environment: [String: String] = [:], included: Set<Gate> = Set(Gate.allCases)) -> Features {
        let gates = Gate.allCases.enumerated().map { #""\#($1.rawValue)": {"verdict": "\#(verdicts[$0 % verdicts.count])", "subVerdicts": {}}"# }
        let report = CapabilityReport(json: Data(#"{"X": {\#(gates.joined(separator: ","))}}"#.utf8), osBuild: "X")
        return Features(report: report, environment: environment, included: included)
    }

    private static let states: [State] = {
        let idle = EngineSnapshot.Seat(id: agents[0], lease: mail, runningAction: nil)
        let typing = EngineSnapshot.Seat(id: agents[1], lease: editor, runningAction: .typeText)
        let clicking = EngineSnapshot.Seat(id: agents[0], lease: mail, runningAction: .click)
        let windowless = EngineSnapshot.Seat(id: agents[2], lease: nil, runningAction: nil)
        let path = "/Applications/Example Terminal.app/Contents/MacOS/Terminal"
        let app = ConnectingApp(signer: .team(identifier: "com.example.terminal", team: "ABCDE12345"), claimedName: "Terminal", path: path)
        let tool = ConnectingApp(signer: .unproven, claimedName: "tool", path: "/tmp/tool")
        let second = KeyCombination.stopCandidates[1]
        return [
            State(caption: "The state is not known yet", snapshot: nil, connections: .starting),
            State(caption: "No agent"),
            State(caption: "Several agents", snapshot: engine([idle, typing, windowless])),
            State(caption: "An open prompt: Agent 1 waits for an answer", snapshot: engine([clicking, typing]), waiting: [agents[0]]),
            State(
                caption: "Why nothing happened", snapshot: engine([idle, EngineSnapshot.Seat(id: agents[1], lease: editor, runningAction: nil), windowless]),
                outcomes: [.refused(.humanPresent), .denied(.risk(.risky)), .stopped(.windowClosed, eventsPosted: 0)], unanswered: [agents[1]]
            ),
            State(caption: "Stopped by the person", snapshot: engine([idle], stopped: .humanStop)),
            State(caption: "Stopped by sleep", snapshot: engine([idle], stopped: .macSlept)),
            State(caption: "Stopped by the locked screen", snapshot: engine([idle], stopped: .screenLocked)),
            State(caption: "Stopped by another user", snapshot: engine([idle], stopped: .otherUser)),
            State(caption: "Accessibility and Screen Recording are missing", missing: [.accessibility, .screenRecording]),
            State(caption: "Every reason why a feature is off", features: features(
                "go", "go", "untested", "go", "no-go", "go", environment: [Features.publicOnlySwitch: "1"], included: [.sameAppFocus]
            )),
            State(caption: "No feature is tested on this macOS", features: Features(
                report: CapabilityReport(json: nil, osBuild: "X"), environment: [:], included: []
            )),
            State(caption: "Two connection requests on hold, one chosen", held: [
                ConnectionPace.Held(app: app, isChosen: true), ConnectionPace.Held(app: tool, isChosen: false),
            ]),
            State(caption: "Two apps asked to connect, one is allowed", snapshot: engine([idle]), answered: [
                AnsweredApp(app: app, isAllowed: true), AnsweredApp(app: tool, isAllowed: false),
            ]),
            State(caption: "A key may be stuck", snapshot: engine([idle], stuck: [editor: [.cdp]])),
            State(caption: "The stop shortcut was taken, another is used", hotKey: .registered(second, wanted: KeyCombination.stopCandidates[0])),
            State(caption: "No stop shortcut is free", hotKey: .unavailable),
            State(caption: "Agents cannot connect", connections: .refused(.notSigned)),
            State(caption: "This version cannot act", canAct: false),
            State(
                caption: "Clicks in an app are paused", snapshot: engine([EngineSnapshot.Seat(id: agents[0], lease: editor, runningAction: nil)]),
                outcomes: [.refused(.clicksDisturbedPerson)], paused: [
                    PausedApp(identifier: "com.example.editor", name: "Editor", change: .windowCameForward, mayBePerson: false),
                    PausedApp(identifier: "com.example.mail", name: "Mail", change: .appCameForward, mayBePerson: true),
                ]
            ),
            State(
                caption: "An agent asks again for what was denied", snapshot: engine([idle, typing]), outcomes: [.deniedBefore(.risk(.risky))],
                repeating: [agents[0]]
            ),
        ]
    }()

    private func menu(_ state: State, _ language: String) -> (menu: NSMenu, icon: String) {
        let app = AppMenu(
            features: state.features, canAct: state.canAct, browser: AgentBrowser(open: {}, close: {}), text: AppText(languages: [language]), quit: {}
        )
        app.connections = state.connections
        let names = SeatNames(directory: Windows(), text: Localizer(preferences: [language]))
        let menu = StatusMenu(
            text: names.text, appItems: { app.items() }
        )
        var traces = SeatTraces()
        for (place, outcome) in state.outcomes.enumerated() {
            let seat = Self.agents[place], receipt = ActionReceipt(
                seat: seat, intent: .click, outcome: outcome, backend: nil, proximity: nil, guardReport: nil, unreleased: []
            )
            traces.apply(CursorUpdate(position: UInt64(place), event: .finished(receipt)))
        }
        let model = MenuModel(
            board: SeatBoard(snapshot: state.snapshot, traces: traces), waiting: state.waiting, heldBack: state.held, names: names, hotKey: state.hotKey,
            isAsking: !state.waiting.isEmpty, unanswered: state.unanswered, missing: state.missing, problem: app.problem,
            answered: state.answered, paused: state.paused, repeating: state.repeating
        )
        menu.show(model)
        let button = NSButton()
        menu.drawIcon(on: button)
        // The menu's items belong to it, and only the test holds it.
        return (menu.menu, "\(model.status.symbol), tooltip: \(button.toolTip ?? "none")")
    }

    private func tree(_ menu: NSMenu, _ indent: String = "", known: inout [String]) -> [String] {
        menu.items.flatMap { item -> [String] in
            if item.isSeparatorItem { return [indent + "----"] }
            let image = switch item.identifier {
            case _ where item.image == nil: ""
            case MenuPart.agent: "(cursor) "
            case MenuPart.pausedApp: "(pause) "
            default: "(!) "
            }
            let marks = (item.state == .on ? "[x] " : "") + image
            let key = item.shortcut.map { "  {\($0)}" } ?? ""
            let tip = item.toolTip.map { "  {tooltip: \($0)}" } ?? ""
            let line = indent + marks + item.title + key + (item.isEnabled ? "" : "  [disabled]") + tip
            var lines = [line] + (item.subtitle.map { [indent + "    " + $0] } ?? [])
            if let submenu = item.submenu {
                let all = tree(submenu, indent + "    > ", known: &known)
                lines += all == known ? [indent + "    > (as above)"] : all
                known = all
            }
            return lines
        }
    }

    @Test(arguments: ["en", "ko"])
    func theMenuInEveryState(language: String) throws {
        var text = """
        The menu of Polypointer in every state (\(language)), from its real items.

        [disabled]  the system draws the item dimmed, and it cannot be chosen
        [x]         a checkmark
        (!)         a warning triangle
        (pause)     a pause symbol
        (cursor)    the mark of the agent's cursor in its color
        {...}       a shortcut in the menu's own column. A shortcut inside a title is only text.
        >           an item of the submenu above
        The indented line below an item is its subtitle.

        """
        var submenu: [String] = []
        for state in Self.states {
            let (menu, icon) = menu(state, language)
            text += "\n\n=== \(state.caption)\nIcon: \(icon)\n\n"
            text += tree(menu, known: &submenu).joined(separator: "\n").filter { $0 != "\u{2068}" && $0 != "\u{2069}" }
        }
        try Picture.write(Data(text.utf8), "menu-\(language).txt")
    }

    @Test func aDrawnStandInOfTheMenu() throws {
        // Menus take the text size of the system and have no setting of their own, so only the looks differ.
        for look in [NSAppearance.Name.aqua, .darkAqua] + Picture.increasedContrast {
            var cells: [NSView] = []
            for (index, state) in Self.states.enumerated() {
                for language in ["en", "ko"] {
                    let view = MenuStandIn(menu(state, language).menu, caption: state.caption)
                    try check(view, "menu-stand-in-\(index)-\(language)", look)
                    cells.append(view)
                }
            }
            for (name, state, caption) in [
                ("features", "Every reason", "The submenu of the features"), ("apps", "Two apps asked", "The submenu of the apps that asked to connect"),
            ] {
                for language in ["en", "ko"] {
                    let items = menu(try #require(Self.states.first { $0.caption.hasPrefix(state) }), language).menu.items
                    let view = MenuStandIn(try #require(items.lazy.compactMap(\.submenu).first), caption: caption)
                    try check(view, "menu-stand-in-\(name)-\(language)", look)
                    cells.append(view)
                }
            }
            let rows = stride(from: 0, to: cells.count, by: 4).map { start in
                (caption: "", views: (start..<start + 4).map { $0 < cells.count ? cells[$0] : NSView() })
            }
            try Picture.sheet("menu-stand-in\(look == .aqua ? "" : "-" + look.look)", columns: ["English", "Korean", "English", "Korean"], rows: rows)
        }
    }
}

private extension NSMenuItem {
    /// As the menu shows it at the end of the line.
    var shortcut: String? {
        guard !keyEquivalent.isEmpty else { return nil }
        let flags = [(NSEvent.ModifierFlags.control, "\u{2303}"), (.option, "\u{2325}"), (.shift, "\u{21E7}"), (.command, "\u{2318}")]
        let key = ["\u{1B}": "\u{238B}", "\u{8}": "\u{232B}"][keyEquivalent] ?? keyEquivalent.uppercased()
        return flags.filter { keyEquivalentModifierMask.contains($0.0) }.map(\.1).joined() + key
    }
}

/// Drawn by hand after the look of a system menu, to judge lengths, order and weight. The system's own
/// menu can look different.
@MainActor
private final class MenuStandIn: NSStackView {
    convenience init(_ menu: NSMenu, caption: String) {
        self.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 7
        edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 0)
        let title = NSTextField(labelWithString: "\(caption) (drawn stand-in)")
        title.font = .systemFont(ofSize: 10)
        title.textColor = .systemBlue
        addArrangedSubview(title)
        for item in menu.items { addArrangedSubview(item.isSeparatorItem ? Self.separator() : Self.row(item)) }
        setFrameSize(CGSize(width: fittingSize.width + 14, height: fittingSize.height))
    }

    private static func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: 240).isActive = true
        return line
    }

    private static func row(_ item: NSMenuItem) -> NSView {
        func text(_ string: String, _ size: CGFloat, _ color: NSColor) -> NSTextField {
            let label = NSTextField(labelWithString: string)
            label.font = .menuFont(ofSize: size)
            label.textColor = item.isEnabled ? color : .disabledControlTextColor
            return label
        }
        let mark = text(item.state == .on ? "\u{2713}" : "", 13, .labelColor)
        mark.widthAnchor.constraint(equalToConstant: 14 + 12 * CGFloat(item.indentationLevel)).isActive = true
        let end = item.submenu == nil ? item.shortcut.map { "      " + $0 } ?? "" : "  \u{203A}"
        let texts = NSStackView(views: [text(item.title + end, 13, .labelColor)])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 0
        if let detail = item.subtitle { texts.addArrangedSubview(text(detail, 11, .secondaryLabelColor)) }
        let row = NSStackView(views: [mark] + (item.image.map { [NSImageView(image: $0)] } ?? []) + [texts])
        row.spacing = 5
        return row
    }
}
