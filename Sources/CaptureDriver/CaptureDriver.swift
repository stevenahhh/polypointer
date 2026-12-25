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
    /// Too many picture calls of closed windows were never answered, for this seat or for all together. Asking
    /// again does not help unless the system still answers some of them.
    case usedUp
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
    /// A picture call whose window closes may never be answered. It holds no thread then and gives its place
    /// back, but it cannot be ended and what the system keeps for it is not known. So these are bounded apart.
    /// The limit of a seat holds for one connection only: a program that connects again gets a new seat, which
    /// starts at 0, so it can still use up all of them.
    static let maxClosed = 256
    static let maxClosedPerSeat = 64
    /// How old the last answers about window and lease may be when an image is returned.
    static let maxAnswerAge = Duration.milliseconds(100)

    private let screen: any CaptureSystem
    private let lookup: any WindowLookup
    private let clock: any EngineClock
    private let timeout: Duration
    private let ownPID: Int32
    private let encode: @Sendable (CGImage) -> Data?
    /// Captures whose calls have not all returned, including those given up on.
    private let state = Mutex(State())

    private struct State {
        var pending: [Ticket: Pending] = [:]
        var isLooking = false
        var mustLookAgain = false
    }

    private struct Pending {
        let seat: SeatID?
        /// Parts that still run.
        var parts = 1
        /// 1 while a call into ScreenCaptureKit has returned and its answer is missing, so that no thread waits.
        var unanswered = 0
        var isClosed = false

        var isWaiting: Bool { unanswered > 0 && !isClosed }
    }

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
    /// `maxAnswerAge` before the return, and the window or the lease can end right after. The window server
    /// can also go on listing a window that its app has just closed, and the report of the app takes some
    /// milliseconds. An image can therefore arrive some tens of milliseconds after the close, or later if the
    /// app does not report the close at once; it shows the window as it was right before. A caller
    /// that learns of a lost lease cancels its task, and drops an image it already got.
    ///
    /// `seat` is the one that holds the lease; only the screen cases have none.
    public func capture(
        _ window: WindowRef, by seat: SeatID?, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> CapturedImage {
        guard window.pid != ownPID else { throw .leaseLost }
        let ticket = try begin(window, by: seat)
        defer {
            endPart(of: ticket)
            releaseClosed()
        }
        let deadline = clock.now + timeout
        let (image, start) = try await bounded(ticket, until: deadline) { [self] () async throws(CaptureError) in
            try await run(window, ticket, until: deadline, isLeased: isLeased)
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
            guard !lookup.isCloseReported(window) else { throw .unavailable }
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

    private func begin(_ window: WindowRef, by seat: SeatID?) throws(CaptureError) -> Ticket {
        do throws(CaptureError) {
            return try state.withLock { state throws(CaptureError) in
                let closed = state.pending.values.filter(\.isClosed)
                guard closed.count < Self.maxClosed, closed.count(where: { $0.seat == seat }) < Self.maxClosedPerSeat
                else { throw .usedUp }
                let open = state.pending.filter { !$0.value.isClosed }
                let own = open.keys.count { $0.window == window }
                guard own == 0 || (own < Self.maxPendingPerWindow && open.count < Self.maxPendingForSecond) else { throw .busy }
                guard open.count < Self.maxPending else { throw .overloaded }
                let ticket = Ticket(window: window)
                state.pending[ticket] = Pending(seat: seat)
                return ticket
            }
        } catch {
            releaseClosed()
            throw error
        }
    }

    private func beginPart(of ticket: Ticket) {
        state.withLock { $0.pending[ticket]?.parts += 1 }
    }

    private func endPart(of ticket: Ticket) {
        state.withLock { state in
            state.pending[ticket]?.parts -= 1
            if state.pending[ticket]?.parts == 0 { state.pending[ticket] = nil }
        }
    }

    private func startWaiting(_ ticket: Ticket) {
        let isGivenUp = state.withLock { state in
            state.pending[ticket]?.unanswered += 1
            return state.pending[ticket].map { $0.isWaiting && $0.parts == 1 } ?? false
        }
        if isGivenUp { releaseClosed() }
    }

    /// False when the capture must not go on: its window was gone for a moment, and others have the places now.
    private func takeAnswer(_ ticket: Ticket) -> Bool {
        state.withLock { state in
            state.pending[ticket]?.unanswered -= 1
            guard state.pending[ticket]?.isClosed == true else { return true }
            guard state.pending.values.count(where: { !$0.isClosed }) < Self.maxPending else { return false }
            state.pending[ticket]?.isClosed = false
            return true
        }
    }

    /// Looks which windows with an unanswered call are gone. Their calls no longer take a place. Only one look
    /// runs at a time, because it can block.
    private func releaseClosed() {
        let isFirst = state.withLock { state in
            guard state.pending.values.contains(where: \.isWaiting) else { return false }
            defer { state.isLooking = true }
            if state.isLooking { state.mustLookAgain = true }
            return !state.isLooking
        }
        guard isFirst else { return }
        Task.detached { [self] in
            repeat {
                let windows = state.withLock { state in
                    state.mustLookAgain = false
                    return Set(state.pending.filter(\.value.isWaiting).keys.map(\.window))
                }
                for window in windows {
                    guard await isGone(window) else { continue }
                    state.withLock { state in
                        for (ticket, pending) in state.pending where ticket.window == window && pending.isWaiting {
                            state.pending[ticket]?.isClosed = true
                        }
                    }
                }
            } while state.withLock { state in
                state.isLooking = state.mustLookAgain
                return state.isLooking
            }
        }
    }

    /// An app can keep a window that it closed. The window server then lists it off screen.
    private func isGone(_ window: WindowRef) async -> Bool {
        await offPool { [lookup] in
            do { return try lookup.facts(of: window)?.isOnScreen != true } catch { return false }
        }
    }

    private struct Shareable: Sendable {
        let size: CGSize
        let filter: any CaptureFilter
        let contentSize: CGSize
        let pixelsPerPoint: Double
    }

    private func run(
        _ window: WindowRef, _ ticket: Ticket, until deadline: Moment, isLeased: @escaping @Sendable () async -> Bool
    ) async throws(CaptureError) -> (CapturedImage, WindowFacts) {
        let start = try await check(window, against: nil, until: deadline, isLeased: isLeased)

        try await requirePermission()
        let listed = try await ask(ticket) { [screen] in screen.windows($0) }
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
        let taken = try await ask(ticket) { found.filter.frame(width: geometry.width, height: geometry.height, $0) }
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
        guard !facts.mayBeClosed else { throw .unavailable }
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

    /// A call into ScreenCaptureKit, which answers later or never.
    private func ask<T: Sendable>(
        _ ticket: Ticket, _ start: @escaping @Sendable (@escaping @Sendable (T) -> Void) -> Void
    ) async throws(CaptureError) -> T {
        let (result, mayGoOn): (T, Bool) = await answer { [self] done in
            start { result in done((result, self.takeAnswer(ticket))) }
            startWaiting(ticket)
        }
        guard mayGoOn else { throw .overloaded }
        return result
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
    /// The app reported a close, and the window server still lists the window.
    var mayBeClosed = false
}

protocol WindowLookup: Sendable {
    /// Nil when no window has this identifier in this process. Throws when there is no answer.
    func facts(of window: WindowRef) throws -> WindowFacts?
    /// Whether the app has reported that the window closed. It returns at once.
    func isCloseReported(_ window: WindowRef) -> Bool
}

struct LiveWindowLookup: WindowLookup {
    let catalog: WindowCatalog

    func facts(of window: WindowRef) throws -> WindowFacts? {
        guard let info = try catalog.windows().first(where: { $0.window == window }) else { return nil }
        return WindowFacts(size: info.frame.size, isOnScreen: info.isOnScreen, process: info.processStart,
            resizes: catalog.resizes(of: window), mayBeClosed: catalog.mayBeClosed(window))
    }

    func isCloseReported(_ window: WindowRef) -> Bool { catalog.isCloseReported(window) }
}
