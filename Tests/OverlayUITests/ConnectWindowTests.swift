import AppKit
import Testing
@testable import OverlayUI

@MainActor
struct ConnectWindowTests {
    private static let command = "/Applications/Polypointer.app/Contents/Helpers/SeatRelay"

    private func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }

    @Test func thePersonCanCopyOrSelectTheWholeCommand() throws {
        var copied: [String] = []
        let view = ConnectView(command: Self.command, text: Localizer(preferences: ["en"]), onCopy: { copied.append($0) }, onDone: {})
        let line = try #require(all(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == Self.command })
        #expect(line.isSelectable)
        // Nothing of it is cut.
        let needed = line.sizeThatFits(NSSize(width: line.preferredMaxLayoutWidth, height: 10_000)).height
        view.layoutSubtreeIfNeeded()
        #expect(line.frame.height >= needed)
        let button = try #require(all(view).compactMap { $0 as? NSButton }.first { $0.title == "Copy" })
        func frames() -> [CGRect] {
            view.layoutSubtreeIfNeeded()
            return all(view).filter { !($0.superview is NSButton) }.map(\.frame)
        }
        let before = frames()
        _ = button.target?.perform(button.action, with: button)
        #expect(copied == [Self.command])
        #expect(button.title == "Copied" && frames() == before)
    }

    /// Nothing is shown here.
    @Test func bothWindowsAreAsLargeAsTheirPages() {
        let text = Localizer(preferences: ["en"]), center = PermissionCenter(access: FakePermissionAccess())
        let windows = [
            ConnectWindow(command: Self.command, text: text).prepared(),
            StartPage(center: center, text: text, content: { .init(permissions: center.rows) }).prepared(),
        ]
        for window in windows {
            let page = window.contentView?.fittingSize ?? .zero
            #expect(page.width > 400 && page.height > 150)
            // A window rounds its size.
            let room = window.contentRect(forFrameRect: window.frame).size
            #expect(abs(room.width - page.width) < 1 && abs(room.height - page.height) < 1)
        }
    }
}
