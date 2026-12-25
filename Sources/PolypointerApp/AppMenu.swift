import AppKit
import MCPHost
import OverlayUI
import SystemKit

/// The app's own part of the menu: why no agent can connect or act, the features, the browser and "Quit".
@MainActor
final class AppMenu {
    enum Connections: Equatable {
        case starting, open
        case refused(HostRefusal)
        case failed(EndpointError)
    }

    var connections = Connections.starting { didSet { onChange?() } }
    var onChange: (@MainActor () -> Void)?
    private let features: Features
    private let canAct: Bool
    private let browser: AgentBrowser?
    private var isOpeningBrowser = false
    private var browserFailure: AgentBrowser.Failure?
    private let text: AppText
    private let quit: @MainActor () -> Void

    init(
        features: Features, canAct: Bool, browser: AgentBrowser?, text: AppText,
        quit: @escaping @MainActor () -> Void
    ) {
        self.features = features
        self.canAct = canAct
        self.browser = browser
        self.text = text
        self.quit = quit
    }

    var problem: AppProblem? { text.problem(connections) ?? (canAct ? nil : text.cannotAct) }

    /// Made anew each time the menu opens.
    func items() -> [NSMenuItem] {
        let list = NSMenuItem(title: text.features, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for gate in Gate.allCases { submenu.addItem(row(text.feature(gate, features.whyOff(gate)))) }
        list.submenu = submenu
        let quitItem = NSMenuItem(title: text.quit, action: #selector(quitPressed), keyEquivalent: "q")
        quitItem.target = self
        return [browserItem(), list, .separator(), quitItem]
    }

    private func browserItem() -> NSMenuItem {
        let item = NSMenuItem(title: text.openBrowser, action: #selector(openBrowserPressed), keyEquivalent: "")
        item.target = self
        let off = features.whyOff(.browserBackground)
        item.isEnabled = off == nil && browser != nil && !isOpeningBrowser
        item.subtitle = off.map { text.state($0) } ?? browserFailure.map(text.problem)
        return item
    }

    @objc private func openBrowserPressed() {
        guard let browser, !isOpeningBrowser else { return }
        (isOpeningBrowser, browserFailure) = (true, nil)
        Task {
            do throws(AgentBrowser.Failure) { try await browser.open() } catch { browserFailure = error }
            isOpeningBrowser = false
        }
    }

    private func row(_ line: AppText.Line) -> NSMenuItem {
        let item = NSMenuItem(title: line.title, action: nil, keyEquivalent: "")
        item.subtitle = line.detail
        item.isEnabled = false
        return item
    }

    @objc private func quitPressed() { quit() }
}
