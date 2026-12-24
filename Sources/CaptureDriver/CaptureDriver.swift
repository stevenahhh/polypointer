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
    /// Nothing solid touches one of the four sides of the picture. It may contain a shadow, which would
    /// shift every point, or the window draws its own shape inside a transparent margin. Asking again does
    /// not help while the window looks like this.
    case borderEmpty
    /// An earlier capture of this window has not returned.
    case busy
    /// Too many captures of all windows together have not returned. This says nothing about this window.
    case overloaded
    case deadline
    /// The caller's task was cancelled.
    case cancelled
    /// The system gave no window list, no image or one in which nothing was drawn. This says nothing
    /// about the window being closed.
    case unavailable
}

/// Takes pictures of one leased window at a time, covered or not, and keeps them in memory only.
public final class WindowCapture: Sendable {
    /// Bounds the captures that never return, each of which can hold a thread, for each window and
    /// for all together. Dispatch gives out several times as many threads.
    static let maxPendingPerWindow = 2
    static let maxPending = 16
    /// From here on a window gets no second capture, so that a few windows that hang again and again
    /// leave places for others. Four seats with two captures each stay below it.
    static let maxPendingForSecond = 8
    /// How old the last answers about window and lease may be when an image is returned.
    static let maxAnswerAge = Duration.milliseconds(100)

    private let screen: any CaptureSystem
    private let lookup: any WindowLookup
    private let clock: any EngineClock
    private let timeout: Duration
    private let ownPID: Int32
    private let encode: @Sendable (CGImage) -> Data?
    /// Captures whose calls have not all returned, including those given up on, each with the number
    /// of its parts that still run.
    private let pending = Mutex<[Ticket: Int]>([:])

    private struct Ticket: Hashable {
        let window: WindowRef
        let id = UUID()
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
    /// A window that changes its size and back between the lookups before and after the picture is noticed only
    /// if the catalog watches it and its app reports the change before the last lookup. Otherwise the points of
    /// the image can be off, so take points for actions from the elements.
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
        let ticket = try begin(window)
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

    private func begin(_ window: WindowRef) throws(CaptureError) -> Ticket {
        try pending.withLock { pending throws(CaptureError) in
            let own = pending.keys.count { $0.window == window }
            let all = pending.count
            guard own == 0 || (own < Self.maxPendingPerWindow && all < Self.maxPendingForSecond) else { throw .busy }
            guard all < Self.maxPending else { throw .overloaded }
            let ticket = Ticket(window: window)
            pending[ticket] = 1
            return ticket
        }
    }

    private func beginPart(of ticket: Ticket) {
        pending.withLock { $0[ticket]? += 1 }
    }

    private func endPart(of ticket: Ticket) {
        pending.withLock { pending in
            let left = (pending[ticket] ?? 1) - 1
            pending[ticket] = left > 0 ? left : nil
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
        // The lookups before and after the picture agree. They cannot see a window that was resized for
        // the picture and is back; a rectangle can, but macOS 27.3 gives none with a single picture.
        guard frame.image.width == geometry.width, frame.image.height == geometry.height,
              frame.windowSize.map({ CaptureGeometry.isSame($0, start.size) }) ?? true
        else { throw .geometryUncertain }
        let encoded: Result<Data, CaptureError> = await offPool { [encode] in
            if WindowBorder.hasGap(in: frame.image) {
                return .failure(WindowBorder.isBlank(frame.image) ? .unavailable : .borderEmpty)
            }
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
        guard let facts = answer else { throw .leaseLost }
        if let start, start.process != facts.process {
            // Missing on one side only, it is no evidence of another process.
            throw start.process == nil || facts.process == nil ? .unavailable : .leaseLost
        }
        guard facts.isOnScreen else { throw .notOnScreen }
        if let start, start.resizes != facts.resizes || !CaptureGeometry.isSame(start.size, facts.size) {
            throw .geometryUncertain
        }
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
    let process: ProcessStart?
    /// Only a difference says something.
    var resizes = 0
}

protocol WindowLookup: Sendable {
    /// Nil when no window has this identifier in this process. Throws when there is no answer.
    func facts(of window: WindowRef) throws -> WindowFacts?
}

struct LiveWindowLookup: WindowLookup {
    let catalog: WindowCatalog

    func facts(of window: WindowRef) throws -> WindowFacts? {
        guard let info = try catalog.windows().first(where: { $0.window == window }) else { return nil }
        return WindowFacts(size: info.frame.size, isOnScreen: info.isOnScreen, process: info.processStart,
            resizes: catalog.resizes(of: window))
    }
}
