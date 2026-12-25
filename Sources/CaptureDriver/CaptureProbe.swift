import CoreGraphics
import CoreMedia
import Darwin
import ScreenCaptureKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// What one capture saw on its way: numbers only, never a picture.
@_spi(CaptureProbe) public struct CaptureMeasurement: Sendable {
    /// Which check refused the picture.
    public enum Refusal: String, Sendable {
        case lookup, notification, listing, filter, conversion, pictureSize, screenRect, border
    }

    /// What ScreenCaptureKit attached to the picture.
    public struct Frame: Sendable {
        public let screenRect: CGRect?
        public let contentRect: CGRect?
        public let contentScale: Double?
        public let scaleFactor: Double?
        /// The raw value of `SCFrameStatus`; 0 is complete.
        public let status: Int?
        /// What was attached at all. Nil when nothing was, which differs from values that could not be read.
        public let keys: [String]?
    }

    public fileprivate(set) var error: CaptureError?
    public fileprivate(set) var refusal: Refusal?
    /// The listing and the picture.
    public fileprivate(set) var callsIntoCaptureKit = 0
    /// How often window and lease were asked for.
    public fileprivate(set) var questions = 0
    /// Sizes in points: at the first lookup, in the listing, of the filter, and of the frame.
    public fileprivate(set) var windowSize: CGSize?
    public fileprivate(set) var listedSize: CGSize?
    public fileprivate(set) var contentSize: CGSize?
    public fileprivate(set) var capturedSize: CGSize?
    public fileprivate(set) var pixelsPerPoint: Double?
    public fileprivate(set) var askedPixels: CGSize?
    public fileprivate(set) var picturePixels: CGSize?
    public fileprivate(set) var frame: Frame?
    /// Of 255: the strongest alpha of the top, bottom, left and right line of pixels.
    public fileprivate(set) var borderAlpha: [UInt8?] = []
    /// The picture call, on CLOCK_MONOTONIC_RAW. Log only differences: the values show when this Mac
    /// was started.
    public fileprivate(set) var pictureStart: UInt64?
    public fileprivate(set) var pictureEnd: UInt64?
    /// Whether the call itself returned. While it has not, it holds a thread.
    public fileprivate(set) var pictureCallReturned = false
    /// On the same clock: when the last size lookup before the picture call began, and when the first one
    /// after it ended. A window that has another size only between them is not noticed.
    public fileprivate(set) var lookupBeforePicture: UInt64?
    public fileprivate(set) var lookupAfterPicture: UInt64?
    /// How long before the return the last answers were asked for.
    public fileprivate(set) var answerAge: Duration?
    fileprivate var sizeChanged = false
    fileprivate var firstResizes: Int?
    fileprivate var wasReported = false
}

/// Runs the product's own capture with every check on, and reports what it saw. For the screen cases in
/// ProbeDriver. Each run has a `WindowCapture` of its own, whose limit on hung captures cannot see earlier
/// runs, so the probe counts the calls that never answered itself and then refuses as `busy`.
@_spi(CaptureProbe) public struct CaptureProbe: Sendable {
    /// What the system is asked for beyond a normal picture.
    enum Control: Sendable { case none, shadow, cursor }

    typealias MakeSystem = @Sendable (
        _ control: Control, _ onBuffer: @escaping @Sendable (CMSampleBuffer) -> Void
    ) -> any CaptureSystem

    private let lookup: any WindowLookup
    private let clock: any EngineClock
    private let timeout: Duration
    private let system: MakeSystem
    private let unanswered = Unanswered()

    public init(catalog: WindowCatalog, clock: any EngineClock, timeout: Duration = .seconds(5)) {
        self.init(lookup: LiveWindowLookup(catalog: catalog), clock: clock, timeout: timeout) {
            LiveCaptureSystem(includesShadow: $0 == .shadow, includesCursor: $0 == .cursor, onBuffer: $1)
        }
    }

    init(lookup: any WindowLookup, clock: any EngineClock, timeout: Duration, system: @escaping MakeSystem) {
        self.lookup = lookup
        self.clock = clock
        self.timeout = timeout
        self.system = system
    }

    public func measuredCapture(
        _ window: WindowRef, isLeased: @escaping @Sendable () async -> Bool
    ) async -> (Result<CapturedImage, CaptureError>, CaptureMeasurement) {
        await run(window, .none, isLeased: isLeased)
    }

    /// The control: the system is asked for the shadow too, and every check stays on. It never returns
    /// the picture, so nothing can use it to observe a window.
    public func measureWithShadow(
        _ window: WindowRef, isLeased: @escaping @Sendable () async -> Bool
    ) async -> CaptureMeasurement {
        await run(window, .shadow, isLeased: isLeased).1
    }

    /// The other control: the system is asked for the cursor too. Only what `count` finds leaves this, never the picture.
    public func measureWithCursor(
        _ window: WindowRef, count: @escaping @Sendable (CapturedImage) -> Int?, isLeased: @escaping @Sendable () async -> Bool
    ) async -> (count: Int?, seen: CaptureMeasurement) {
        let (result, seen) = await run(window, .cursor, isLeased: isLeased)
        return ((try? result.get()).flatMap(count), seen)
    }

    private func run(
        _ window: WindowRef, _ control: Control, isLeased: @escaping @Sendable () async -> Bool
    ) async -> (Result<CapturedImage, CaptureError>, CaptureMeasurement) {
        guard !unanswered.isFull(window) else {
            var refused = CaptureMeasurement()
            refused.error = .busy
            return (.failure(.busy), refused)
        }
        let record = Record()
        let measured = MeasuredSystem(
            base: system(control) { buffer in
                let frame = CaptureMeasurement.Frame(buffer)
                record.update { $0.frame = frame }
            }, record: record, unanswered: UnansweredOfWindow(all: unanswered, window: window))
        let capture = WindowCapture(
            screen: measured, lookup: MeasuredLookup(base: lookup, clock: clock, record: record), clock: clock, timeout: timeout)
        let result: Result<CapturedImage, CaptureError>
        do throws(CaptureError) {
            result = .success(try await capture.capture(window, by: nil, isLeased: isLeased))
        } catch {
            result = .failure(error)
        }
        return (result, record.finish(result, at: clock.now))
    }
}

extension CaptureMeasurement.Frame {
    init(_ buffer: CMSampleBuffer) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
        let details = (attachments as? [[SCStreamFrameInfo: Any]])?.first
        func rect(_ key: SCStreamFrameInfo) -> CGRect? {
            (details?[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        screenRect = rect(.screenRect)
        contentRect = rect(.contentRect)
        contentScale = details?[.contentScale] as? Double
        scaleFactor = details?[.scaleFactor] as? Double
        status = details?[.status] as? Int
        keys = (attachments as? [NSDictionary])?.first.map { $0.allKeys.map { "\($0)" }.sorted() }
    }
}

/// Calls into ScreenCaptureKit without an answer, over all runs of one probe.
private final class Unanswered: Sendable {
    private let counts = Mutex<[WindowRef: Int]>([:])

    func isFull(_ window: WindowRef) -> Bool {
        counts.withLock { counts in
            counts[window, default: 0] >= WindowCapture.maxPendingPerWindow
                || counts.values.reduce(0, +) >= WindowCapture.maxClosedPerSeat
        }
    }

    func change(_ window: WindowRef, by change: Int) { counts.withLock { $0[window, default: 0] += change } }
}

private struct UnansweredOfWindow {
    let all: Unanswered
    let window: WindowRef

    func begin() { all.change(window, by: 1) }
    func end() { all.change(window, by: -1) }
}

private final class Record: Sendable {
    private struct State {
        var measurement = CaptureMeasurement()
        var picture: CGImage?
        var lastQuestion: Moment?
    }

    private let state = Mutex(State())

    func update(_ change: (inout CaptureMeasurement) -> Void) { state.withLock { change(&$0.measurement) } }

    func asked(at moment: Moment) {
        state.withLock { state in
            state.lastQuestion = moment
            state.measurement.questions += 1
        }
    }

    func took(_ frame: CapturedFrame) {
        state.withLock { state in
            state.picture = frame.image
            state.measurement.picturePixels = CGSize(width: frame.image.width, height: frame.image.height)
            state.measurement.capturedSize = frame.windowSize
        }
    }

    func finish(_ result: Result<CapturedImage, CaptureError>, at now: Moment) -> CaptureMeasurement {
        let (picture, asked, seen) = state.withLock { ($0.picture, $0.lastQuestion, $0.measurement) }
        var measurement = seen
        if let picture { measurement.borderAlpha = WindowBorder.strongestAlphas(in: picture) }
        measurement.answerAge = asked.map { now.sinceOrigin - $0.sinceOrigin }
        if case .failure(let error) = result {
            measurement.error = error
            measurement.refusal = measurement.refusal(of: error)
        }
        return measurement
    }
}

private extension CaptureMeasurement {
    /// In the order in which the capture checks.
    func refusal(of error: CaptureError) -> Refusal? {
        if error == .borderEmpty { return .border }
        guard error == .geometryUncertain, let windowSize else { return nil }
        func differs(_ size: CGSize?) -> Bool { size.map { !CaptureGeometry.isSame($0, windowSize) } ?? false }
        if sizeChanged { return .lookup }
        if wasReported { return .notification }
        if differs(listedSize) { return .listing }
        if differs(contentSize) { return .filter }
        guard let askedPixels else { return .conversion }
        if picturePixels != askedPixels { return .pictureSize }
        return .screenRect
    }
}

private struct MeasuredLookup: WindowLookup {
    let base: any WindowLookup
    let clock: any EngineClock
    let record: Record

    func isCloseReported(_ window: WindowRef) -> Bool { base.isCloseReported(window) }

    func facts(of window: WindowRef) throws -> WindowFacts? {
        record.asked(at: clock.now)
        let began = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let facts = try base.facts(of: window)
        let ended = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        if let size = facts?.size, let resizes = facts?.resizes {
            record.update { measurement in
                if measurement.firstResizes ?? resizes != resizes { measurement.wasReported = true }
                measurement.firstResizes = measurement.firstResizes ?? resizes
                if measurement.pictureStart == nil {
                    measurement.lookupBeforePicture = began
                } else if measurement.lookupAfterPicture == nil {
                    measurement.lookupAfterPicture = ended
                }
                if let first = measurement.windowSize {
                    if !CaptureGeometry.isSame(first, size) { measurement.sizeChanged = true }
                } else {
                    measurement.windowSize = size
                }
            }
        }
        return facts
    }
}

private struct MeasuredSystem: CaptureSystem {
    let base: any CaptureSystem
    let record: Record
    let unanswered: UnansweredOfWindow

    func isPermitted() -> Bool { base.isPermitted() }

    func windows(_ done: @escaping @Sendable (Result<[any ShareableWindow], CaptureError>) -> Void) {
        record.update { $0.callsIntoCaptureKit += 1 }
        unanswered.begin()
        base.windows { [record, unanswered] listed in
            unanswered.end()
            done(listed.map { $0.map { MeasuredWindow(base: $0, record: record, unanswered: unanswered) } })
        }
    }
}

private struct MeasuredWindow: ShareableWindow {
    let base: any ShareableWindow
    let record: Record
    let unanswered: UnansweredOfWindow

    var window: WindowRef? { base.window }
    var size: CGSize { base.size }

    func filter() -> any CaptureFilter {
        let filter = base.filter()
        let (listed, content, scale) = (base.size, filter.contentSize, filter.pixelsPerPoint)
        record.update { measurement in
            measurement.listedSize = listed
            measurement.contentSize = content
            measurement.pixelsPerPoint = scale
        }
        return MeasuredFilter(base: filter, record: record, unanswered: unanswered)
    }
}

private struct MeasuredFilter: CaptureFilter {
    let base: any CaptureFilter
    let record: Record
    let unanswered: UnansweredOfWindow

    var contentSize: CGSize { base.contentSize }
    var pixelsPerPoint: Double { base.pixelsPerPoint }

    func frame(width: Int, height: Int, _ done: @escaping @Sendable (Result<CapturedFrame, CaptureError>) -> Void) {
        defer { record.update { $0.pictureCallReturned = true } }
        record.update { measurement in
            measurement.callsIntoCaptureKit += 1
            measurement.askedPixels = CGSize(width: width, height: height)
            measurement.pictureStart = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }
        unanswered.begin()
        base.frame(width: width, height: height) { [record, unanswered] taken in
            unanswered.end()
            record.update { $0.pictureEnd = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
            if case .success(let frame) = taken { record.took(frame) }
            done(taken)
        }
    }
}
