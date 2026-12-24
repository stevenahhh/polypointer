import CoreGraphics
import Darwin
import Dispatch
import Foundation
import SeatCore
import Synchronization
import SystemKit

public enum CaptureError: Error, Hashable, Sendable {
    /// Screen Recording is not granted. No system prompt was shown.
    case permissionMissing
    /// The window closed, its identifier now names another window, or the lease ended. This app's
    /// own windows can never be leased, so they count as that too.
    case leaseLost
    /// Minimized, hidden or on another Space. What the system still holds of such a window may be old.
    case notOnScreen
    /// The window was resized meanwhile, or its size is not certain, so pixels could not be
    /// converted to window points. Ask again.
    case geometryUncertain
    /// Earlier captures of this window have not returned.
    case busy
    case deadline
    /// The caller's task was cancelled.
    case cancelled
    /// The system gave no window list or no image. This says nothing about the window being closed.
    case unavailable
}

/// Takes pictures of one leased window at a time, covered or not, and keeps them in memory only.
public final class WindowCapture: Sendable {
    /// Bounds what captures that never return can pile up, for each window on its own.
    static let maxPendingPerWindow = 2
    /// How old the oldest answer may be when a check ends.
    static let maxAnswerAge = Duration.milliseconds(250)

    private let screen: any CaptureSystem
    private let lookup: any WindowLookup
    private let clock: any EngineClock
    private let timeout: Duration
    private let ownPID: Int32
    /// Captures whose system calls have not all returned, including those given up on.
    private let pending = Mutex<[WindowRef: Int]>([:])

    public convenience init(catalog: WindowCatalog, clock: any EngineClock, timeout: Duration = .seconds(5)) {
        self.init(screen: LiveCaptureSystem(), lookup: LiveWindowLookup(catalog: catalog), clock: clock, timeout: timeout)
    }

    init(
        screen: any CaptureSystem, lookup: any WindowLookup, clock: any EngineClock, timeout: Duration,
        ownPID: Int32 = getpid()
    ) {
        self.screen = screen
        self.lookup = lookup
        self.clock = clock
        self.timeout = timeout
        self.ownPID = ownPID
    }

    /// Returns the whole window, or throws within the timeout and returns no image.
    ///
    /// `isLeased` says whether the caller's seat still holds `window`. It is asked before the
    /// capture, between its steps and after the image is ready. A caller that learns of a lost
    /// lease earlier cancels its task.
    public func capture(
        _ window: WindowRef, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> CapturedImage {
        guard window.pid != ownPID else { throw .leaseLost }
        guard begin(window) else { throw .busy }
        let deadline = clock.now + timeout
        // The first answer wins. The system calls cannot be interrupted, so a late one finds no reader.
        let (answers, answer) = AsyncStream.makeStream(
            of: Result<CapturedImage, CaptureError>.self, bufferingPolicy: .bufferingOldest(1)
        )
        let work = Task.detached { [self] in
            let result: Result<CapturedImage, CaptureError>
            do throws(CaptureError) {
                result = .success(try await run(window, until: deadline, isLeased: isLeased))
            } catch {
                result = .failure(error)
            }
            end(window)
            answer.yield(result)
        }
        let timer = Task.detached { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            answer.yield(.failure(.deadline))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        guard let first = await iterator.next(), !Task.isCancelled else { throw .cancelled }
        return try first.get()
    }

    private func begin(_ window: WindowRef) -> Bool {
        pending.withLock { pending in
            guard pending[window, default: 0] < Self.maxPendingPerWindow else { return false }
            pending[window, default: 0] += 1
            return true
        }
    }

    private func end(_ window: WindowRef) {
        pending.withLock { pending in
            let left = pending[window, default: 0] - 1
            pending[window] = left > 0 ? left : nil
        }
    }

    private func run(
        _ window: WindowRef, until deadline: Moment, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> CapturedImage {
        let start = try await check(window, against: nil, until: deadline, isLeased: isLeased)

        try await requirePermission()
        let listed = await outcome { [screen] in try await screen.windows() }
        // Checked before the outcome is judged: a window that closed is the reason for what failed.
        _ = try await check(window, against: start, until: deadline, isLeased: isLeased)
        guard let shared = try listed.get().first(where: { $0.window == window }) else { throw .unavailable }
        let filter = shared.filter()
        guard CaptureGeometry.isSame(shared.size, start.size), CaptureGeometry.isSame(filter.contentSize, start.size),
              let geometry = CaptureGeometry(window: start.size, pixelsPerPoint: filter.pixelsPerPoint)
        else { throw .geometryUncertain }

        try await requirePermission()
        let taken = await outcome { try await filter.image(width: geometry.width, height: geometry.height) }
        var encoded: Data?
        if case .success(let image) = taken, image.width == geometry.width, image.height == geometry.height {
            encoded = await offPool { PNG.encode(image) }
        }
        // Last, because encoding takes time in which the window can close or change.
        _ = try await check(window, against: start, until: deadline, isLeased: isLeased)
        let image = try taken.get()
        guard image.width == geometry.width, image.height == geometry.height else { throw .geometryUncertain }
        guard let encoded else { throw .unavailable }
        return CapturedImage(data: encoded, geometry: geometry)
    }

    /// The one rule for whether a capture may go on, applied before, between and after its steps.
    /// Both questions take time, in which the answer to the first can become false, so a check that
    /// took too long is made again.
    private func check(
        _ window: WindowRef, against start: WindowFacts?, until deadline: Moment,
        isLeased: @Sendable () async -> Bool
    ) async throws(CaptureError) -> WindowFacts {
        while true {
            let asked = clock.now
            let found = await offPool { [lookup] in Result { try lookup.facts(of: window) } }
            let leased = await isLeased()
            guard !Task.isCancelled else { throw .cancelled }
            guard clock.now < deadline else { throw .deadline }
            guard leased else { throw .leaseLost }
            guard case .success(let answer) = found else { throw .unavailable }
            guard let facts = answer, start == nil || start?.process == facts.process else { throw .leaseLost }
            guard facts.isOnScreen else { throw .notOnScreen }
            if let start, !CaptureGeometry.isSame(start.size, facts.size) { throw .geometryUncertain }
            if clock.now <= asked + Self.maxAnswerAge { return facts }
        }
    }

    /// Asked right before every call into ScreenCaptureKit, which may prompt without the grant.
    private func requirePermission() async throws(CaptureError) {
        guard await offPool({ [screen] in screen.isPermitted() }) else { throw .permissionMissing }
        guard !Task.isCancelled else { throw .cancelled }
    }

    private func outcome<T>(_ call: () async throws -> T) async -> Result<T, CaptureError> {
        do {
            return .success(try await call())
        } catch {
            return .failure(error as? CaptureError ?? .unavailable)
        }
    }

    /// Runs blocking work outside Swift's thread pool: a call that hangs there could hold up the
    /// timers that bound it.
    private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

struct WindowFacts: Equatable, Sendable {
    let size: CGSize
    let isOnScreen: Bool
    /// When the owning process started, in microseconds; tells a reused process identifier apart.
    let process: UInt64?
}

protocol WindowLookup: Sendable {
    /// Nil when no window has this identifier in this process. Throws when there is no answer.
    func facts(of window: WindowRef) throws -> WindowFacts?
}

struct LiveWindowLookup: WindowLookup {
    let catalog: WindowCatalog

    func facts(of window: WindowRef) throws -> WindowFacts? {
        guard let info = try catalog.windows().first(where: { $0.window == window }) else { return nil }
        return WindowFacts(size: info.frame.size, isOnScreen: info.isOnScreen, process: Self.processStart(window.pid))
    }

    private static func processStart(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}
