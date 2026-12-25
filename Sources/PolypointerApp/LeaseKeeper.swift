import SeatCore
import SeatEngine
import Synchronization
import SystemKit

/// Ends the lease of a window that closed, whose app may no longer be leased, or that nobody can watch
/// any more. The engine learns of all this only from here.
///
/// Closes are passed on one after the other, in the order of the catalog, and nothing slow runs in
/// between: a close that is told late would end the lease of the next window with the same numbers.
/// Whether an app is denied is always decided with a window list taken in that moment.
final class LeaseKeeper: Sendable {
    private let host: SeatHost
    private let catalog: WindowCatalog
    private let listings: Listings
    private let denyList: LeaseDenyList
    private let windowClosed: @Sendable () -> Void
    private let windowVacated: @Sendable (WindowRef) -> Void
    private let tasks = Mutex<[Task<Void, Never>]>([])
    /// Leased tabs that could not be watched, because they were not selected or because a tab that was
    /// just selected cannot be told from the others yet. They keep their lease.
    let unwatchedTabs = Mutex<Set<WindowRef>>([])

    /// `windowClosed` runs after the engine was told of a close.
    init(
        host: SeatHost, catalog: WindowCatalog, listings: Listings, denyList: LeaseDenyList,
        windowClosed: @escaping @Sendable () -> Void, windowVacated: @escaping @Sendable (WindowRef) -> Void
    ) {
        self.host = host
        self.catalog = catalog
        self.listings = listings
        self.denyList = denyList
        self.windowClosed = windowClosed
        self.windowVacated = windowVacated
    }

    /// Call it once, before the first seat opens.
    func start() {
        let events = host.engine.cursorEvents()
        let started = [
            Task { for await window in self.catalog.closedWindows { await self.close(window) } },
            Task { for await window in self.catalog.lostWatches { Task { await self.watchAgain(window) } } },
            Task { await self.followLeases(events) },
        ]
        tasks.withLock { $0 = started }
    }

    func stop() {
        for task in tasks.withLock({ $0 }) { task.cancel() }
    }

    /// Looks for leased windows whose app is denied by now, and for tabs that the person selected again.
    /// `listed` only raises the suspicion.
    func look(at listed: [WindowInfo]) async {
        let leased = await leasedWindows()
        for info in listed where leased.contains(info.window) && denyList.denies(info.bundleIdentifier) {
            Task { await self.endIfDenied(info.window) }
        }
        for info in listed where info.isOnScreen && unwatchedTabs.withLock({ $0.remove(info.window) }) != nil {
            Task { await self.watchAgain(info.window, isTab: true) }
        }
    }

    private func close(_ window: WindowRef) async {
        unwatchedTabs.withLock { _ = $0.remove(window) }
        _ = try? listings.take()
        await host.engine.windowClosed(window)
        windowClosed()
    }

    private func followLeases(_ events: AsyncStream<CursorUpdate>) async {
        var position: UInt64 = 0
        var held: Set<WindowRef> = []
        for await update in events {
            // The stream drops its oldest events when this falls behind; a lease may be among them.
            if update.position != position + 1 {
                let snapshot = await host.snapshot(), leased = Set(snapshot.seats.compactMap(\.lease))
                for window in leased { Task { await self.lookAfterLeasing(window) } }
                for window in held.subtracting(leased).subtracting(snapshot.leaving) { windowVacated(window) }
                held = leased.union(snapshot.leaving)
            }
            position = update.position
            switch update.event {
            case .leased(_, let window?):
                held.insert(window)
                Task { await self.lookAfterLeasing(window) }
            // Another agent may have it by now, or have had it, and then its release may still run.
            case .vacated(_, let window) where await !isInUse(window):
                if held.remove(window) != nil { windowVacated(window) }
            default: break
            }
        }
    }

    /// The agent leased the window as an earlier list described it. Between that list and the lease
    /// the app can have changed its identifier and the window can have closed, and both were told when
    /// nobody held the window.
    private func lookAfterLeasing(_ window: WindowRef) async {
        await endIfDenied(window)
        // Without a watch the close is still reported by the next list, and every action takes one.
        switch try? await catalog.watch(window) {
        case .closed: await close(window)
        case .unselectedTab: watchOnceSelected(window)
        case .watching, .ambiguous, .unavailable, nil: return
        }
    }

    private func endIfDenied(_ window: WindowRef) async {
        // A window that is not listed has closed, and the catalog reports that itself.
        guard let info = try? listings.take().first(where: { $0.window == window }),
              denyList.denies(info.bundleIdentifier)
        else { return }
        await host.endLeaseIfDenied(LeaseCandidate(window: window, bundleIdentifier: info.bundleIdentifier))
    }

    private func watchAgain(_ window: WindowRef, isTab: Bool = false) async {
        guard await leasedWindows().contains(window) else { return }
        switch try? await catalog.watch(window) {
        case .watching: return
        case .closed: await close(window)
        case .unselectedTab: watchOnceSelected(window)
        // The next list tries again, and reports the window if it closed.
        case .ambiguous where isTab, .unavailable where isTab, nil where isTab: watchOnceSelected(window)
        case .ambiguous, .unavailable, nil:
            // What cannot be told apart from another window counts as unidentified, and the engine
            // ends the lease of such a window.
            await host.endLeaseIfDenied(LeaseCandidate(window: window, bundleIdentifier: nil))
        }
    }

    private func watchOnceSelected(_ tab: WindowRef) { unwatchedTabs.withLock { _ = $0.insert(tab) } }

    private func isInUse(_ window: WindowRef) async -> Bool {
        let now = await host.snapshot()
        return now.leaving.contains(window) || now.seats.contains { $0.lease == window }
    }

    private func leasedWindows() async -> Set<WindowRef> { Set(await host.snapshot().seats.compactMap(\.lease)) }
}
