import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// Every state of the surfaces around the prompts.
@MainActor
struct SurfaceRenderTests {
    /// The window is never shown, so its title and buttons are grey. It takes a picture of itself, because its
    /// frame cannot lie in another view.
    private func window(_ language: String) -> NSView {
        let window = PermissionWindow(center: PermissionCenter(access: FakePermissionAccess()), text: Localizer(preferences: [language])).prepared()
        return WindowPicture(window)
    }

    @Test func thePermissionPageInEveryState() throws {
        let names: [Permission: String] = [.accessibility: "accessibility", .screenRecording: "recording", .inputMonitoring: "input"]
        func page(_ granted: [Permission], secondMouse: Bool, _ language: String) -> NSView {
            let access = FakePermissionAccess(), center = PermissionCenter(access: access)
            access.granted = Set(granted)
            center.setSecondMouseEnabled(secondMouse)
            return PermissionView(rows: center.rows, text: Localizer(preferences: [language])) { _ in }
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
        rows.append(try Picture.row("The whole window, not in front", "permissions-window", window))
        try Picture.sheet("permissions", rows: rows)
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
