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
    /// How old the last answers about window and lease may be when an image is returned.
    static let maxAnswerAge = Duration.milliseconds(100)

    private let screen: any CaptureSystem
    private let lookup: any WindowLookup
    private let clock: any EngineClock
    private let timeout: Duration
    private let ownPID: Int32
    private let encode: @Sendable (CGImage) -> Data?
    private let pending = Mutex(Pending())

    /// Captures whose calls have not all returned, including those given up on.
    private struct Pending {
        var nextID: UInt64 = 0
        /// For each capture, how many parts of it still run.
        var parts: [WindowRef: [UInt64: Int]] = [:]
    }

    private struct Ticket {
        let window: WindowRef
        let id: UInt64
    }

    public convenience init(catalog: WindowCatalog, clock: any EngineClock, timeout: Duration = .seconds(5)) {
        self.init(screen: LiveCaptureSystem(), lookup: LiveWindowLookup(catalog: catalog), clock: clock, timeout: timeout)
    }

    init(
        screen: any CaptureSystem, lookup: any WindowLookup, clock: any EngineClock, timeout: Duration,
        ownPID: Int32 = getpid(), encode: @escaping @Sendable (CGImage) -> Data? = PNG.encode
    ) {
        self.screen = screen
        self.lookup = lookup
        self.clock = clock
        self.timeout = timeout
        self.ownPID = ownPID
        self.encode = encode
    }

    /// Returns the whole window, or throws within the timeout and returns no image.
    ///
    /// `isLeased` says whether the caller's seat still holds `window`. It is asked before the
    /// capture, between its steps and, together with the window, once more after everything else.
    /// A gap remains that cannot be closed: both answers were true when they were given, up to
    /// `maxAnswerAge` before the return, and the window or the lease can end right after. A caller
    /// that learns of a lost lease cancels its task, and drops an image it already got.
    public func capture(
        _ window: WindowRef, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> CapturedImage {
        guard window.pid != ownPID else { throw .leaseLost }
        guard let ticket = begin(window) else { throw .busy }
        defer { endPart(of: ticket) }
        let deadline = clock.now + timeout
        let (image, start) = try await bounded(ticket, until: deadline) { [self] () async throws(CaptureError) in
            try await run(window, until: deadline, isLeased: isLeased)
        }
        while true {
            let asked = clock.now
            _ = try await bounded(ticket, until: deadline) { [self] () async throws(CaptureError) in
                try await check(window, against: start, until: deadline, isLeased: isLeased)
            }
            // No wait from here to the return.
            let now = clock.now
            guard !Task.isCancelled else { throw .cancelled }
            guard now < deadline else { throw .deadline }
            if now <= asked + Self.maxAnswerAge { return image }
        }
    }

    /// Waits for `work` until the deadline or a cancellation. The calls in it cannot be
    /// interrupted, so a late result finds no reader.
    private func bounded<T: Sendable>(
        _ ticket: Ticket, until deadline: Moment, _ work: @escaping @Sendable () async throws(CaptureError) -> T
    ) async throws(CaptureError) -> T {
        let (answers, answer) = AsyncStream.makeStream(
            of: Result<T, CaptureError>.self, bufferingPolicy: .bufferingOldest(1)
        )
        beginPart(of: ticket)
        let worker = Task.detached { [self] in
            let result: Result<T, CaptureError>
            do throws(CaptureError) {
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            endPart(of: ticket)
            answer.yield(result)
        }
        let timer = Task.detached { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            answer.yield(.failure(.deadline))
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        guard let first = await iterator.next() else { throw .cancelled }
        return try first.get()
    }

    private func begin(_ window: WindowRef) -> Ticket? {
        pending.withLock { pending in
            guard pending.parts[window, default: [:]].count < Self.maxPendingPerWindow else { return nil }
            pending.nextID += 1
            pending.parts[window, default: [:]][pending.nextID] = 1
            return Ticket(window: window, id: pending.nextID)
        }
    }

    private func beginPart(of ticket: Ticket) {
        pending.withLock { $0.parts[ticket.window]?[ticket.id]? += 1 }
    }

    private func endPart(of ticket: Ticket) {
        pending.withLock { pending in
            let left = (pending.parts[ticket.window]?[ticket.id] ?? 1) - 1
            pending.parts[ticket.window]?[ticket.id] = left > 0 ? left : nil
            if pending.parts[ticket.window]?.isEmpty == true { pending.parts[ticket.window] = nil }
        }
    }

    private struct Shareable: Sendable {
        let size: CGSize
        let filter: any CaptureFilter
        let contentSize: CGSize
        let pixelsPerPoint: Double
    }

    private func run(
        _ window: WindowRef, until deadline: Moment, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> (CapturedImage, WindowFacts) {
        let start = try await check(window, against: nil, until: deadline, isLeased: isLeased)

        try await requirePermission()
        let listed = await answer { [screen] in screen.windows($0) }
        // Checked before the outcome is judged: a window that closed is the reason for what failed.
        _ = try await check(window, against: start, until: deadline, isLeased: isLeased)
        let windows = try listed.get()
        let found = await offPool { () -> Shareable? in
            guard let shared = windows.first(where: { $0.window == window }) else { return nil }
            let filter = shared.filter()
            return Shareable(
                size: shared.size, filter: filter, contentSize: filter.contentSize, pixelsPerPoint: filter.pixelsPerPoint)
        }
        guard let found else { throw .unavailable }
        guard CaptureGeometry.isSame(found.size, start.size), CaptureGeometry.isSame(found.contentSize, start.size),
              let geometry = CaptureGeometry(window: start.size, pixelsPerPoint: found.pixelsPerPoint)
        else { throw .geometryUncertain }

        try await requirePermission()
        let taken = await answer { found.filter.frame(width: geometry.width, height: geometry.height, $0) }
        _ = try await check(window, against: start, until: deadline, isLeased: isLeased)
        let frame = try taken.get()
        // The lookups cannot see a window that was resized for the picture and is back; the frame can.
        guard frame.image.width == geometry.width, frame.image.height == geometry.height,
              let captured = frame.windowSize, CaptureGeometry.isSame(captured, start.size)
        else { throw .geometryUncertain }
        let encoded: Result<Data, CaptureError> = await offPool { [encode] in
            if WindowBorder.isEmpty(in: frame.image) { return .failure(.geometryUncertain) }
            return encode(frame.image).map { .success($0) } ?? .failure(.unavailable)
        }
        return (CapturedImage(data: try encoded.get(), geometry: geometry), start)
    }

    /// The one rule for whether a capture may go on, applied before, between and after its steps.
    private func check(
        _ window: WindowRef, against start: WindowFacts?, until deadline: Moment,
        isLeased: @Sendable () async -> Bool
    ) async throws(CaptureError) -> WindowFacts {
        let found = await offPool { [lookup] in Result { try lookup.facts(of: window) } }
        let leased = await isLeased()
        guard !Task.isCancelled else { throw .cancelled }
        guard clock.now < deadline else { throw .deadline }
        guard leased else { throw .leaseLost }
        guard case .success(let answer) = found else { throw .unavailable }
        guard let facts = answer, start == nil || start?.process == facts.process else { throw .leaseLost }
        guard facts.isOnScreen else { throw .notOnScreen }
        if let start, !CaptureGeometry.isSame(start.size, facts.size) { throw .geometryUncertain }
        return facts
    }

    /// Asked right before every call into ScreenCaptureKit, which may prompt without the grant.
    private func requirePermission() async throws(CaptureError) {
        guard await offPool({ [screen] in screen.isPermitted() }) else { throw .permissionMissing }
        guard !Task.isCancelled else { throw .cancelled }
    }

    /// Runs work that may block outside Swift's thread pool, which has one thread per core: calls
    /// that hang there would hold up the timers that bound them. This includes starting a call
    /// that answers later.
    private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await answer { $0(work()) }
    }

    private func answer<T: Sendable>(_ start: @escaping @Sendable (@escaping @Sendable (T) -> Void) -> Void) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { start { continuation.resume(returning: $0) } }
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
