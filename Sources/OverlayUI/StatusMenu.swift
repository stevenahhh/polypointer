import AppKit
import SeatCore

/// Names for rows of the menu, so that a test can find them whatever their texts are.
package enum MenuPart {
    package static let stuckInput = NSUserInterfaceItemIdentifier("menu.stuckInput")
    package static let agent = NSUserInterfaceItemIdentifier("menu.agent")
    package static let pausedApp = NSUserInterfaceItemIdentifier("menu.pausedApp")
}

/// The menu bar menu. The status, stop and resume items never change place, so a click aimed at
/// one cannot land on another when an agent acts while the menu is open. Stop is always enabled:
/// what the menu shows can be out of date, and a second stop does no harm.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let text: Localizer
    private let stop: @MainActor () -> Void
    private let resume: @MainActor () -> Void
    private let openPermissions: @MainActor () -> Void
    private let openConnect: @MainActor () -> Void
    private let allowClicks: @MainActor (PausedApp) -> Void
    private let takeBack: @MainActor (AnsweredApp) -> Void
    private let showDenied: @MainActor (SeatID) -> Void
    private let choose: @MainActor (ConnectingApp) -> Void
    /// Items the app adds at the end, for example "Quit".
    private let appItems: @MainActor () -> [NSMenuItem]
    private let refresh: @MainActor () -> Void

    private let statusItem = NSMenuItem()
    private let stopItem = NSMenuItem()
    private let resumeItem = NSMenuItem()
    private var fixedCount = 0
    private var shown: MenuModel?
    /// The held programs listed when the menu opened. Their rows stay in place until it closes.
    private var openRows: [MenuModel.HeldRow]?
    private var barItem: NSStatusItem?

    init(
        text: Localizer, stop: @escaping @MainActor () -> Void = {}, resume: @escaping @MainActor () -> Void = {},
        openPermissions: @escaping @MainActor () -> Void = {}, openConnect: @escaping @MainActor () -> Void = {},
        allowClicks: @escaping @MainActor (PausedApp) -> Void = { _ in },
        choose: @escaping @MainActor (ConnectingApp) -> Void = { _ in }, takeBack: @escaping @MainActor (AnsweredApp) -> Void = { _ in },
        showDenied: @escaping @MainActor (SeatID) -> Void = { _ in },
        appItems: @escaping @MainActor () -> [NSMenuItem] = { [] },
        refresh: @escaping @MainActor () -> Void = {}
    ) {
        self.text = text
        self.stop = stop
        self.resume = resume
        self.openPermissions = openPermissions
        self.openConnect = openConnect
        self.allowClicks = allowClicks
        self.takeBack = takeBack
        self.showDenied = showDenied
        self.choose = choose
        self.appItems = appItems
        self.refresh = refresh
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        configure(stopItem, title: text(.menuStopAll), action: #selector(stopPressed))
        // These keys are the same on every layout.
        stopItem.allowsAutomaticKeyEquivalentLocalization = false
        configure(resumeItem, title: text(.menuResume), action: #selector(resumePressed))
        for item in [statusItem, stopItem, resumeItem] { menu.addItem(item) }
        fixedCount = menu.items.count
    }

    func install() {
        guard barItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu
        barItem = item
        drawIcon()
    }

    func remove() {
        if let barItem { NSStatusBar.system.removeStatusItem(barItem) }
        barItem = nil
    }

    func show(_ model: MenuModel) {
        guard model != shown else { return }
        // Only to show it. A press reaches the registrar and never this item, also while the menu is open.
        stopItem.keyEquivalent = model.stopShortcut?.menuKey ?? ""
        stopItem.keyEquivalentModifierMask = model.stopShortcut?.menuModifiers ?? []
        resumeItem.isEnabled = model.canResume
        statusItem.title = model.status.title
        statusItem.subtitle = model.status.detail
        let old = shown
        shown = model
        if old?.warnings != model.warnings || old?.seats != model.seats || old?.notice != model.notice || old?.held != model.held
            || old?.hasMoreHeld != model.hasMoreHeld || old?.answered != model.answered {
            rebuildVariablePart(model)
        }
        drawIcon()
    }

    /// Window titles and app items can change without an engine event.
    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        if let shown { rebuildVariablePart(shown) }
    }

    private func rebuildVariablePart(_ model: MenuModel) {
        while menu.items.count > fixedCount { menu.removeItem(at: fixedCount) }
        addHeldRows(model)
        if let notice = model.notice { menu.addItem(note(notice.title, notice.detail)) }
        addSeparator()
        for warning in model.warnings { menu.addItem(warningItem(warning)) }
        addSeparator()
        for row in model.seats {
            menu.addItem(rowItem(row))
            if let seat = row.hushed { menu.addItem(showDeniedItem(seat)) }
        }
        addSeparator()
        let connect = NSMenuItem()
        configure(connect, title: text(.menuConnect), action: #selector(connectPressed))
        if model.seats.isEmpty { connect.subtitle = text(.menuConnectDetail) }
        menu.addItem(connect)
        if !model.answered.isEmpty { menu.addItem(answeredItem(model.answered)) }
        let permissions = NSMenuItem()
        configure(permissions, title: text(.menuPermissions), action: #selector(permissionsPressed))
        menu.addItem(permissions)
        for item in appItems() { menu.addItem(item) }
    }

    /// Above everything that changes its length, for the same reason as the fixed items.
    private func addHeldRows(_ model: MenuModel) {
        let rows = openRows ?? model.held
        guard !rows.isEmpty else { return }
        addSeparator()
        menu.addItem(note(text(.menuHeld), text(.menuHeldDetail)))
        for row in rows {
            let now = model.held.first { $0.app == row.app }
            let item = NSMenuItem()
            configure(item, title: row.lines.title, action: #selector(heldPressed))
            item.subtitle = row.lines.detail
            item.representedObject = row.app
            item.state = now?.isChosen == true ? .on : .off
            item.isEnabled = now?.isChosen == false
            menu.addItem(item)
        }
        if model.held.contains(where: \.isChosen) {
            let minutes = ConnectionPace.choiceTime.components.seconds / 60
            menu.addItem(note(text(.menuHeldChosen, String(minutes))))
        }
        if model.hasMoreHeld { menu.addItem(note(text(.menuHeldMore))) }
        addSeparator()
    }

    /// Parts can be missing, so two neighbors may both ask for one.
    private func addSeparator() {
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
    }

    func menuWillOpen(_ menu: NSMenu) { openRows = shown?.held }

    func menuDidClose(_ menu: NSMenu) { openRows = nil }

    private func drawIcon() {
        if let button = barItem?.button { drawIcon(on: button) }
    }

    /// Any button will do, so the icon can be seen without being in the menu bar.
    func drawIcon(on button: NSButton) {
        guard let shown else { return }
        let name = switch shown.status.symbol {
        case .unknown: "cursorarrow"
        case .running: "cursorarrow.motionlines"
        case .noShortcut: "exclamationmark.circle"
        case .waiting: "hand.raised.fill"
        case .stopped: "cursorarrow.slash"
        case .problem: "exclamationmark.triangle.fill"
        }
        let label = "\(shown.status.title): \(shown.status.detail)"
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: label)
        button.toolTip = label
    }

    private func configure(_ item: NSMenuItem, title: String, action: Selector?) {
        item.title = title
        item.target = self
        item.action = action
    }

    private func note(_ title: String, _ detail: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.subtitle = detail
        item.isEnabled = false
        return item
    }

    /// To be read, so not dimmed. Choosing it does nothing.
    private func rowItem(_ row: MenuModel.Row) -> NSMenuItem {
        let item = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
        item.subtitle = row.detail
        item.image = CursorView.mark(slot: row.slot, font: .menuFont(ofSize: 0))
        item.toolTip = row.place
        item.identifier = MenuPart.agent
        return item
    }

    private func showDeniedItem(_ seat: SeatID) -> NSMenuItem {
        let item = NSMenuItem()
        configure(item, title: text(.menuShowDenied), action: #selector(showDeniedPressed))
        // Past the mark of the agent above, to which it belongs.
        item.indentationLevel = 2
        item.representedObject = seat
        return item
    }

    /// Never dimmed, also when all it can do is say what to do.
    private func warningItem(_ warning: MenuModel.Warning) -> NSMenuItem {
        let item = NSMenuItem()
        configure(item, title: warning.title, action: nil)
        item.subtitle = warning.detail
        item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        switch warning.cure {
        case .openPermissions: item.action = #selector(permissionsPressed)
        case .reopenApp: item.identifier = MenuPart.stuckInput
        case .allowClicks(let app):
            item.action = #selector(pausedPressed)
            // Nothing is wrong here that the person must put right.
            item.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: nil)
            (item.identifier, item.representedObject) = (MenuPart.pausedApp, app)
        }
        return item
    }

    /// Below each app stands what the person can take back. A checkmark means that it may connect.
    private func answeredItem(_ rows: [MenuModel.AnsweredRow]) -> NSMenuItem {
        let item = NSMenuItem(title: text(.menuAnswered), action: nil, keyEquivalent: ""), list = NSMenu()
        list.autoenablesItems = false
        for row in rows {
            if !list.items.isEmpty { list.addItem(.separator()) }
            let app = NSMenuItem(title: row.lines.title, action: nil, keyEquivalent: ""), action = NSMenuItem()
            app.subtitle = row.lines.detail
            app.state = row.answered.isAllowed ? .on : .off
            configure(action, title: text(row.answered.isAllowed ? .menuStopAllowing : .menuAskAgain), action: #selector(takeBackPressed))
            action.indentationLevel = 1
            action.representedObject = row.answered
            for line in [app, action] { list.addItem(line) }
        }
        item.submenu = list
        return item
    }

    @objc private func stopPressed() { stop() }
    @objc private func resumePressed() { resume() }
    @objc private func heldPressed(_ item: NSMenuItem) {
        if let app = item.representedObject as? ConnectingApp { choose(app) }
    }

    @objc private func takeBackPressed(_ item: NSMenuItem) {
        if let answered = item.representedObject as? AnsweredApp { takeBack(answered) }
    }

    @objc private func showDeniedPressed(_ item: NSMenuItem) {
        if let seat = item.representedObject as? SeatID { showDenied(seat) }
    }

    @objc private func pausedPressed(_ item: NSMenuItem) {
        if let app = item.representedObject as? PausedApp { allowClicks(app) }
    }

    @objc private func permissionsPressed() { openPermissions() }
    @objc private func connectPressed() { openConnect() }
}
