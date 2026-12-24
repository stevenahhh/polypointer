import AppKit
import MCPHost
import SystemKit

/// The app's own part of the menu: what does not work and why, and "Quit".
@MainActor
final class AppMenu {
    enum Connections: Equatable {
        case starting, open
        case refused(HostRefusal)
        case failed(EndpointError)
    }

    var connections = Connections.starting
    private let features: Features
    private let permissions: Permissions
    private let canAct: Bool
    private let browser: AgentBrowser?
    private var isOpeningBrowser = false
    private var browserFailure: AgentBrowser.Failure?
    private let text: AppText
    private let quit: @MainActor () -> Void

    init(
        features: Features, permissions: Permissions, canAct: Bool, browser: AgentBrowser?, text: AppText,
        quit: @escaping @MainActor () -> Void
    ) {
        self.features = features
        self.permissions = permissions
        self.canAct = canAct
        self.browser = browser
        self.text = text
        self.quit = quit
    }

    /// Made anew each time the menu opens, so a permission granted meanwhile is no longer missing.
    func items() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if let problem = text.problem(connections) { items.append(warning(problem)) }
        for permission in features.neededPermissions where !permissions.isGranted(permission) {
            items.append(warning(text.missing(permission)))
        }
        if !canAct { items.append(row(text.cannotAct)) }
        items.append(browserItem())
        let list = NSMenuItem(title: text.features, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for gate in Gate.allCases { submenu.addItem(row(text.feature(gate, features.whyOff(gate)))) }
        list.submenu = submenu
        let quitItem = NSMenuItem(title: text.quit, action: #selector(quitPressed), keyEquivalent: "")
        quitItem.target = self
        return items + [list, .separator(), quitItem]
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

    private func warning(_ line: AppText.Line) -> NSMenuItem {
        let item = row(line)
        item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        return item
    }

    @objc private func quitPressed() { quit() }
}
