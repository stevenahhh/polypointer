import CoreGraphics
import Foundation
import ImageIO
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
@testable import CaptureDriver
@testable import SystemKit

struct TimedOut: Error {}

/// Fires once and stays fired.
final class Signal: Sendable {
    private struct State {
        var fired = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var hasFired: Bool { state.withLock { $0.fired } }

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

/// Bounds a test await even when the operation ignores cancellation. No test relies on this time passing.
func within<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let (results, result) = AsyncStream.makeStream(of: Result<T, any Error>.self, bufferingPolicy: .bufferingOldest(1))
    let work = Task {
        do { result.yield(.success(try await operation())) } catch { result.yield(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        result.yield(.failure(TimedOut()))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await first in results { return try first.get() }
    throw CancellationError()
}

/// Time moves only through `advance`. A sleep whose deadline has passed returns at once.
final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [(deadline: Moment, woken: Signal)] = []
        var readsUntilHook = 0
        var hook: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let firstSleeper = Signal()

    var now: Moment {
        let (now, hook) = state.withLock { state in
            state.readsUntilHook -= 1
            return (state.now, state.readsUntilHook == 0 ? state.hook : nil)
        }
        hook?()
        return now
    }

    /// Runs `hook` once, during the given read of the time from now on, after its answer was taken.
    func duringRead(_ number: Int, _ hook: @escaping @Sendable () -> Void) {
        state.withLock { ($0.readsUntilHook, $0.hook) = (number, hook) }
    }

    func waitForSleeper() async throws { try await within { await self.firstSleeper.wait() } }

    func sleep(until deadline: Moment) async throws {
        let woken = Signal()
        state.withLock { state in
            if deadline <= state.now { woken.fire() } else { state.sleepers.append((deadline, woken)) }
        }
        firstSleeper.fire()
        await withTaskCancellationHandler { await woken.wait() } onCancel: { woken.fire() }
        try Task.checkCancellation()
    }

    /// Without `wakingSleepers`, time has passed but no timer got to run yet.
    func advance(by duration: Duration, wakingSleepers: Bool = true) {
        let due = state.withLock { state in
            state.now = state.now + duration
            guard wakingSleepers else { return [(deadline: Moment, woken: Signal)]() }
            let now = state.now
            defer { state.sleepers.removeAll { $0.deadline <= now } }
            return state.sleepers.filter { $0.deadline <= now }
        }
        for sleeper in due { sleeper.woken.fire() }
    }
}

/// A point of a capture at which a test can interfere.
enum Step: Hashable, Sendable {
    /// The call number, from 1.
    case leaseQuestion(Int), lookup(Int), permission(Int)
    case listing, filter, imaging, encoding
}

/// The window server, ScreenCaptureKit and the seat's lease, all for `Desk.window`.
final class Desk: Sendable {
    static let window = WindowRef(pid: 100, windowID: 7)
    static let neighbor = WindowRef(pid: 100, windowID: 8)
    static let namesake = WindowRef(pid: 200, windowID: 7)
    static let process = ProcessStart(seconds: 1, microseconds: 0)
    static let marker = CGRect(x: 300, y: 200, width: 12, height: 8)

    struct State {
        var facts: [WindowRef: WindowFacts] = [:]
        var lookupFails = false
        var isLeased = true
        var isPermitted = true
        var listed: [WindowRef?] = [Desk.namesake, Desk.neighbor, Desk.window, nil]
        var sharedSize: CGSize
        var contentSize: CGSize
        /// The size of the window when its picture was taken.
        var capturedSize: CGSize?
        /// The empty part of the picture on each side, in points, as around a shadow.
        var margins = (top: 0.0, left: 0.0, bottom: 0.0, right: 0.0)
        var opacity = 1.0
        var steps: [Step] = []
        var pixelsPerPoint = 2.0
        var listingError: CaptureError?
        var imageError: CaptureError?
        var imageSizeOffset = 0
        var leaseQuestions = 0
        var lookups = 0
        var hooks: [Step: @Sendable () async -> Void] = [:]
        var syncHooks: [Step: @Sendable () -> Void] = [:]
        var listings = 0
        var permissionChecks = 0
        var captured: [WindowRef?] = []
        /// Calls into ScreenCaptureKit made without a permission check right before.
        var unchecked = 0
        var isChecked = false
    }

    private let state: Mutex<State>

    init(size: CGSize = CGSize(width: 800, height: 600), pixelsPerPoint: Double = 2) {
        var state = State(sharedSize: size, contentSize: size, capturedSize: size, pixelsPerPoint: pixelsPerPoint)
        for window in [Self.window, Self.neighbor, Self.namesake] {
            state.facts[window] = WindowFacts(size: size, isOnScreen: true, process: Self.process)
        }
        self.state = Mutex(state)
    }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    func get<T: Sendable>(_ read: (State) -> T) -> T { state.withLock { read($0) } }

    /// Runs `hook` during `step`, before the step's answer is taken. A synchronous one
    /// blocks the thread that made the call; not every step takes an asynchronous one.
    func during(_ step: Step, _ hook: @escaping @Sendable () async -> Void) { set { $0.hooks[step] = hook } }
    func during(_ step: Step, _ hook: @escaping @Sendable () -> Void) { set { $0.syncHooks[step] = hook } }

    /// `step` does not return until the test fires `release`.
    func hang(_ step: Step) -> (entered: Signal, release: Signal) {
        let (entered, release) = (Signal(), Signal())
        during(step) {
            entered.fire()
            await release.wait()
        }
        return (entered, release)
    }

    func isLeased() async -> Bool {
        let number = state.withLock { state in
            state.leaseQuestions += 1
            return state.leaseQuestions
        }
        await run(.leaseQuestion(number))
        return get(\.isLeased)
    }

    private func run(_ step: Step) async {
        runSync(step)
        await get { $0.hooks[step] }?()
    }

    fileprivate func runSync(_ step: Step) {
        set { $0.steps.append(step) }
        get { $0.syncHooks[step] }?()
    }

    /// Like a call into ScreenCaptureKit: the start can block, the answer comes later.
    fileprivate func call(_ step: Step, _ answer: @escaping @Sendable () -> Void) {
        runSync(step)
        let hook = get { $0.hooks[step] }
        Task {
            await hook?()
            answer()
        }
    }

    func encode(_ image: CGImage) -> Data? {
        runSync(.encoding)
        return PNG.encode(image)
    }

    fileprivate func enterCaptureKit() {
        set { state in
            if !state.isChecked { state.unchecked += 1 }
            state.isChecked = false
        }
    }

    /// The window's content stretched to the asked size, black with a white marker.
    fileprivate func draw(width: Int, height: Int, of size: CGSize) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Core Graphics counts from the bottom, window points from the top.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / size.width, y: -CGFloat(height) / size.height)
        let (margins, opacity) = get { ($0.margins, $0.opacity) }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: opacity)
        context.fill(CGRect(
            x: margins.left, y: margins.top, width: size.width - margins.left - margins.right,
            height: size.height - margins.top - margins.bottom))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(Self.marker)
        return context.makeImage()!
    }
}

extension Desk: WindowLookup {
    func facts(of window: WindowRef) throws -> WindowFacts? {
        let number = state.withLock { state in
            state.lookups += 1
            return state.lookups
        }
        runSync(.lookup(number))
        if get(\.lookupFails) { throw CaptureError.unavailable }
        return get { $0.facts[window] }
    }
}

extension Desk: CaptureSystem {
    func isPermitted() -> Bool {
        let number = state.withLock { state in
            state.permissionChecks += 1
            state.isChecked = true
            return state.permissionChecks
        }
        runSync(.permission(number))
        return get(\.isPermitted)
    }

    func windows(_ done: @escaping @Sendable (Result<[any ShareableWindow], CaptureError>) -> Void) {
        enterCaptureKit()
        set { $0.listings += 1 }
        call(.listing) { [self] in
            if let error = get(\.listingError) { return done(.failure(error)) }
            done(.success(get(\.listed).map { FakeWindow(desk: self, window: $0) }))
        }
    }
}

private struct FakeWindow: ShareableWindow, CaptureFilter {
    let desk: Desk
    let window: WindowRef?

    var size: CGSize { desk.get(\.sharedSize) }
    var contentSize: CGSize { desk.get(\.contentSize) }
    var pixelsPerPoint: Double { desk.get(\.pixelsPerPoint) }

    func filter() -> any CaptureFilter {
        desk.runSync(.filter)
        return self
    }

    func frame(width: Int, height: Int, _ done: @escaping @Sendable (Result<CapturedFrame, CaptureError>) -> Void) {
        desk.enterCaptureKit()
        desk.set { $0.captured.append(window) }
        desk.call(.imaging) { [desk] in
            if let error = desk.get(\.imageError) { return done(.failure(error)) }
            let offset = desk.get(\.imageSizeOffset)
            let image = desk.draw(width: width + offset, height: height, of: desk.get(\.contentSize))
            done(.success(CapturedFrame(image: image, windowSize: desk.get(\.capturedSize))))
        }
    }
}

/// The middle of everything bright in a PNG, in pixels from the top left.
func markerCenter(in png: Data) -> (x: Double, y: Double)? {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    let (width, height) = (image.width, image.height)
    var pixels = [UInt8](repeating: 0, count: width * height)
    let drawn = pixels.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard drawn else { return nil }
    var (sumX, sumY, weight) = (0.0, 0.0, 0.0)
    for (index, value) in pixels.enumerated() where value > 0 {
        sumX += Double(value) * (Double(index % width) + 0.5)
        sumY += Double(value) * (Double(index / width) + 0.5)
        weight += Double(value)
    }
    return weight > 0 ? (sumX / weight, sumY / weight) : nil
}
