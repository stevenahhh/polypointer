import CoreGraphics
import SeatCore
import SystemKit

/// A window of the browser as the window server describes it.
struct BrowserWindow: Hashable, Sendable {
    let id: UInt32
    let frame: CGRect
    /// Nil without a title or without the Screen Recording permission.
    let title: String?
}

protocol BrowserWindowListing: Sendable {
    /// The ordinary windows of a process; nil when the system gives no list.
    func windows(of pid: Int32) -> [BrowserWindow]?
}

extension WindowCatalog: BrowserWindowListing {
    func windows(of pid: Int32) -> [BrowserWindow]? {
        guard let listed = try? windows() else { return nil }
        return listed.filter { $0.window.pid == pid && $0.layer == 0 }.map {
            BrowserWindow(id: $0.window.windowID, frame: $0.frame, title: $0.title)
        }
    }
}

/// Finds the page that a window shows. The protocol and the window server share no identifier, so
/// this compares frames and, where these do not settle it, titles. It never picks one of several.
enum PageBinding {
    enum Result: Hashable, Sendable {
        case page(PageCandidate)
        case windowGone
        case ambiguous
        case noPage
    }

    /// Pages of the browser itself, such as settings or saved passwords, are not web pages.
    private static let internalSchemes = ["chrome", "chrome-untrusted", "chrome-extension", "devtools", "view-source"]

    static func fits(_ bounds: CGRect, _ frame: CGRect) -> Bool {
        abs(bounds.minX - frame.minX) < 2 && abs(bounds.minY - frame.minY) < 2
            && abs(bounds.width - frame.width) < 2 && abs(bounds.height - frame.height) < 2
    }

    static func page(for id: UInt32, in windows: [BrowserWindow], among pages: [PageCandidate]) -> Result {
        guard let window = windows.first(where: { $0.id == id }) else { return .windowGone }
        let candidates = pages.filter { fits($0.bounds, window.frame) }
        guard !candidates.isEmpty else { return .noPage }
        let twins = windows.filter { $0.id != id && fits($0.frame, window.frame) }
        guard candidates.count > 1 || !twins.isEmpty else { return usable(candidates[0]) }
        // Tabs of one window, or windows in the same place: only a title that fits exactly one page
        // and no other window tells them apart.
        let named = candidates.filter { shows(window.title, $0.title) }
        guard named.count == 1, !twins.contains(where: { shows($0.title, named[0].title) }) else { return .ambiguous }
        return usable(named[0])
    }

    private static func usable(_ page: PageCandidate) -> Result {
        let scheme = page.url.prefix { $0 != ":" }.lowercased()
        return internalSchemes.contains(scheme) ? .noPage : .page(page)
    }

    /// Chrome may add its name after the title of the page. A missing title is unknown and fits
    /// everything, which can only add ambiguity.
    private static func shows(_ windowTitle: String?, _ pageTitle: String) -> Bool {
        guard let windowTitle, !windowTitle.isEmpty, !pageTitle.isEmpty else { return true }
        return windowTitle == pageTitle || windowTitle.hasPrefix(pageTitle + " - ")
    }
}
