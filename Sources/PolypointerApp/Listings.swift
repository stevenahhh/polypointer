import MCPHost
import OverlayUI
import SeatCore
import Synchronization
import SystemKit

/// Takes every window list of the app, so that the overlay can describe windows from the last one.
final class Listings: Sendable {
    private let catalog: WindowCatalog
    private let last = Mutex<[WindowRef: WindowInfo]>([:])

    init(catalog: WindowCatalog) { self.catalog = catalog }

    @discardableResult
    func take() throws(WindowCatalogError) -> [WindowInfo] {
        let listed = try catalog.windows()
        last.withLock { $0 = Dictionary(listed.map { ($0.window, $0) }) { first, _ in first } }
        return listed
    }

    func identity(of window: WindowRef) -> UInt64? { catalog.identity(of: window) }

    func isWaitingToBeShown(_ window: WindowRef) -> Bool { catalog.isWaitingToBeShown(window) }

    func learn() { catalog.learn() }

    func remembered(_ window: WindowRef) -> WindowInfo? { last.withLock { $0[window] } }
}

/// The windows for the server, which hides those that an agent may not know of.
struct AgentWindows: WindowListing {
    let listings: Listings
    let keeper: LeaseKeeper
    let hides: @Sendable (WindowRef) -> Bool

    func windows() async throws(PerceptionError) -> [MCPHost.WindowDescription] {
        let listed: [WindowInfo]
        do throws(WindowCatalogError) { listed = try listings.take() } catch { throw .notReadable }
        await keeper.look(at: listed)
        // Panels, menus and the Dock have other layers; none of them is a window to work in.
        return listed.filter { $0.layer == 0 && !hides($0.window) }.map {
            MCPHost.WindowDescription(
                window: $0.window, bundleIdentifier: $0.bundleIdentifier, appName: $0.appName, title: $0.title,
                identity: listings.identity(of: $0.window), isOnOtherSpace: listings.isWaitingToBeShown($0.window)
            )
        }
    }

    func learn() { listings.learn() }
}

/// The windows for the overlay.
@MainActor
final class OverlayWindows: SeatDirectory {
    private let listings: Listings

    init(listings: Listings) { self.listings = listings }

    /// An agent's own name for itself proves nothing, so seats are numbered.
    func name(of seat: SeatID) -> String? { nil }

    func describe(_ window: WindowRef) -> OverlayUI.WindowDescription? {
        listings.remembered(window).map { OverlayUI.WindowDescription(appName: $0.appName, title: $0.title, frame: $0.frame) }
    }

    /// Not known without a driver; the cursor then stands in the corner of the window.
    func location(of element: ElementRef, in window: WindowRef) -> WindowPoint? { nil }
}
