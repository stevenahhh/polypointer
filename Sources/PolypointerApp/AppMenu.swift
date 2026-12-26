import AppKit
import MCPHost
import OverlayUI
import SystemKit

/// The app's own part of the menu: why no agent can connect or act, "Quit".
@MainActor
final class AppMenu {
    enum Connections: Equatable {
        case starting, open
        case refused(HostRefusal)
        case failed(EndpointError)
    }

    var connections = Connections.starting { didSet { onChange?() } }
    var onChange: (@MainActor () -> Void)?
    private let canAct: Bool
    private let text: AppText
    private let quit: @MainActor () -> Void

    init(
        canAct: Bool, text: AppText,
        quit: @escaping @MainActor () -> Void
    ) {
        self.canAct = canAct
        self.text = text
        self.quit = quit
    }

    var problem: AppProblem? { text.problem(connections) ?? (canAct ? nil : text.cannotAct) }

    /// Made anew each time the menu opens.
    func items() -> [NSMenuItem] {
        let quitItem = NSMenuItem(title: text.quit, action: #selector(quitPressed), keyEquivalent: "q")
        quitItem.target = self
        return [.separator(), quitItem]
    }

    @objc private func quitPressed() { quit() }
}
