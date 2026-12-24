import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import ScreenCaptureKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import Testing
@testable import CaptureDriver
@testable import SystemKit

private let timeout = Duration.seconds(5)

/// Fires when its last owner lets go of it.
private final class Lifetime: Sendable {
    private let ended: Signal

    init(_ ended: Signal) { self.ended = ended }
    deinit { ended.fire() }
}

private final class Arrivals: Sendable {
    private let missing: Mutex<Int>
    private let complete: Signal

    init(_ count: Int, _ complete: Signal) {
        missing = Mutex(count)
        self.complete = complete
    }

    func arrive() {
        let left = missing.withLock { missing in
            missing -= 1
            return missing
        }
        if left == 0 { complete.fire() }
    }
}

private struct Rig: Sendable {
    let desk: Desk
    let clock: FakeClock
    let capture: WindowCapture

    init(_ desk: Desk = Desk(), clock: FakeClock = FakeClock(), ownPID: Int32 = 1) {
        self.desk = desk
        self.clock = clock
        capture = WindowCapture(screen: desk, lookup: desk, clock: clock, timeout: timeout, ownPID: ownPID,
            encode: { [desk] in desk.encode($0) })
    }

    /// `ended` fires once the capture's own work is over, also when the caller got its answer earlier.
    func start(
        _ window: WindowRef = Desk.window, ended: Signal = Signal()
    ) -> Task<Result<CapturedImage, CaptureError>, Never> {
        Task { [desk, capture] in
            do throws(CaptureError) {
                let life = Lifetime(ended)
                return .success(try await capture.capture(window) { [life] in
                    _ = life
                    return await desk.isLeased()
                })
            } catch {
                return .failure(error)
            }
        }
    }

    func result(_ window: WindowRef = Desk.window) async throws -> Result<CapturedImage, CaptureError> {
        let task = start(window)
        return try await within { await task.value }
    }

    func error(_ window: WindowRef = Desk.window) async throws -> CaptureError? { try await result(window).error }
}

private extension Result {
    var error: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

struct ConversionTests {
    /// The scales are what the system may pick: 1, 2, scaled modes, and any of them for a window on
    /// two displays. The sizes include windows that must be reduced and sizes with half points.
    @Test(arguments: [1.0, 1.5, 2.0, 3.0], [
        CGSize(width: 800, height: 600), CGSize(width: 1001, height: 733), CGSize(width: 640.5, height: 480.5),
        CGSize(width: 3001, height: 1999), CGSize(width: 5120, height: 2880), CGSize(width: 401, height: 4999),
    ])
    func markerIsFoundWithinOnePoint(pixelsPerPoint: Double, size: CGSize) async throws {
        let image = try await Rig(Desk(size: size, pixelsPerPoint: pixelsPerPoint)).result().get()
        let center = try #require(markerCenter(in: image.data))
        let point = image.windowPoint(atPixelX: center.x, y: center.y)
        #expect(abs(point.x - Desk.marker.midX) < 1 && abs(point.y - Desk.marker.midY) < 1)
        #expect(max(image.pixelWidth, image.pixelHeight) <= CapturedImage.maxSide)
    }

    @Test func aWindowWithinTheLimitKeepsEveryPixel() throws {
        let geometry = try #require(CaptureGeometry(window: CGSize(width: 1280, height: 801), pixelsPerPoint: 2))
        #expect(geometry.width == 2560 && geometry.height == 1602 && geometry.scale == 2)
    }

    @Test func aLargeWindowIsReducedAsAWhole() throws {
        let geometry = try #require(CaptureGeometry(window: CGSize(width: 5120, height: 2880), pixelsPerPoint: 2))
        #expect(geometry.width == 2560 && geometry.height == 1440 && geometry.scale == 0.5)
    }

    @Test func oneScaleFitsBothDirectionsAtEverySize() throws {
        var (sizes, coarse) = (0, 0)
        for width in stride(from: 200.0, through: 6000, by: 97) {
            for height in stride(from: 200.0, through: 4000, by: 89) {
                let geometry = try #require(CaptureGeometry(window: CGSize(width: width, height: height), pixelsPerPoint: 2))
                let error = max(
                    abs(Double(geometry.width) / geometry.scale - width), abs(Double(geometry.height) / geometry.scale - height))
                #expect(error <= CaptureGeometry.maxDistortion)
                #expect(max(geometry.width, geometry.height) <= CapturedImage.maxSide)
                sizes += 1
                if error > 0.1 { coarse += 1 }
            }
        }
        #expect(coarse * 50 < sizes, "\(coarse) of \(sizes) sizes are off by more than a tenth of a point")
    }

    @Test(arguments: [
        (CGSize(width: 0, height: 600), 2.0), (CGSize(width: 800, height: 0), 2), (CGSize(width: 800, height: 600), 0),
        (CGSize(width: 800, height: 600), .nan), (CGSize(width: CGFloat.infinity, height: 600), 2),
        (CGRect.null.size, 2), (CGSize(width: 1, height: 9000), 2), (CGSize(width: 9000, height: 5.5), 2),
    ])
    func aSizeThatCannotConvertIsRefused(size: CGSize, pixelsPerPoint: Double) async throws {
        #expect(try await Rig(Desk(size: size, pixelsPerPoint: pixelsPerPoint)).error() == .geometryUncertain)
    }

    @Test(arguments: [
        { @Sendable in $0.sharedSize.width += 1 }, { $0.contentSize.height += 1 },
    ] as [@Sendable (inout Desk.State) -> Void])
    func aSizeTheSystemsDisagreeOnIsRefused(change: @Sendable (inout Desk.State) -> Void) async throws {
        let rig = Rig()
        rig.desk.set(change)
        #expect(try await rig.error() == .geometryUncertain)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func anImageOfAnotherSizeThanAskedIsRefused() async throws {
        let rig = Rig()
        rig.desk.set { $0.imageSizeOffset = 1 }
        #expect(try await rig.error() == .geometryUncertain)
    }

    /// As after a resize that is taken back before the next lookup, or when the system does not say.
    @Test(arguments: [CGSize(width: 1600, height: 1200), CGSize(width: 800, height: 601), nil])
    func aPictureOfAnotherWindowSizeIsRefused(captured: CGSize?) async throws {
        let rig = Rig()
        rig.desk.set { $0.capturedSize = captured }
        #expect(try await rig.error() == .geometryUncertain)
        #expect(rig.desk.get { !$0.steps.contains(.encoding) })
    }

    @Test func aPictureWithAShadowIsRefused() async throws {
        let rig = Rig()
        rig.desk.set { $0.margins = (38, 56, 74, 56) }
        #expect(try await rig.error() == .borderEmpty)
    }

    @Test(arguments: 0..<4)
    func aWindowThatReachesOneBorderIsNotTakenForAShadow(side: Int) async throws {
        let rig = Rig()
        let margins = (0..<4).map { $0 == side ? 0.0 : 40.0 }
        rig.desk.set { $0.margins = (margins[0], margins[1], margins[2], margins[3]) }
        _ = try await rig.result().get()
    }

    @Test func aTranslucentWindowIsNotTakenForAShadow() async throws {
        let rig = Rig()
        rig.desk.set { $0.opacity = 0.2 }
        _ = try await rig.result().get()
    }
}

struct TargetTests {
    @Test func onlyTheLeasedWindowIsCaptured() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.captured) == [Desk.window])
    }

    @Test func anIdentifierOwnedByAnotherProcessIsNotCaptured() async throws {
        let rig = Rig()
        rig.desk.set { $0.listed = [Desk.namesake, Desk.neighbor, nil] }
        #expect(try await rig.error() == .unavailable)
        rig.desk.set { $0.facts[Desk.window] = nil }
        #expect(try await rig.error() == .leaseLost)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func windowsOfThisAppAreNeverCaptured() async throws {
        let rig = Rig(ownPID: Desk.window.pid)
        #expect(try await rig.error() == .leaseLost)
        #expect(rig.desk.get(\.listings) == 0)
    }

    @Test func aFailedLookupIsNotAClosedWindow() async throws {
        let rig = Rig()
        rig.desk.set { $0.lookupFails = true }
        #expect(try await rig.error() == .unavailable)
    }
}

struct PermissionTests {
    @Test func withoutTheGrantCaptureKitIsNotCalled() async throws {
        let rig = Rig()
        rig.desk.set { $0.isPermitted = false }
        #expect(try await rig.error() == .permissionMissing)
        #expect(rig.desk.get(\.listings) == 0 && rig.desk.get(\.captured).isEmpty)
    }

    @Test func aGrantRevokedDuringTheListingStopsTheCapture() async throws {
        let rig = Rig()
        rig.desk.during(.listing) { [desk = rig.desk] in desk.set { $0.isPermitted = false } }
        #expect(try await rig.error() == .permissionMissing)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func everyCallIntoCaptureKitIsCheckedFirst() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.unchecked) == 0 && rig.desk.get(\.permissionChecks) == 2)
    }

    @Test func aRefusalByTheSystemIsAMissingPermission() async throws {
        let declined = LiveCaptureSystem.translate(SCStreamError(.userDeclined))
        #expect(declined == .permissionMissing)
        #expect(LiveCaptureSystem.translate(SCStreamError(.internalError)) == .unavailable)
        let rig = Rig()
        rig.desk.set { $0.imageError = declined }
        #expect(try await rig.error() == .permissionMissing)
        rig.desk.set { $0.listingError = declined }
        #expect(try await rig.error() == .permissionMissing)
    }
}

/// Buffers made here, without a capture.
struct FrameTests {
    private func buffer(width: Int, height: Int, screenRect: CGRect?) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
        let made = try #require(pixels)
        CVPixelBufferLockBaseAddress(made, [])
        let base = try #require(CVPixelBufferGetBaseAddress(made))
        memset(base, 0, CVPixelBufferGetBytesPerRow(made) * height)
        // The second pixel of the last line: blue 10, green 20, red 200, opaque.
        let last = CVPixelBufferGetBytesPerRow(made) * (height - 1)
        for (offset, value) in [UInt8(10), 20, 200, 255].enumerated() {
            base.storeBytes(of: value, toByteOffset: last + 4 + offset, as: UInt8.self)
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        let sample = try CMSampleBuffer(
            imageBuffer: made, formatDescription: CMVideoFormatDescription(imageBuffer: made),
            sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
        let list = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])
        if let screenRect {
            list[0][SCStreamFrameInfo.screenRect.rawValue] = screenRect.dictionaryRepresentation
        }
        return sample
    }

    @Test func pictureAndWindowSizeAreRead() throws {
        let sample = try buffer(width: 37, height: 11, screenRect: CGRect(x: -5, y: 9, width: 18.5, height: 5.5))
        let frame = try #require(LiveCaptureSystem.frame(from: sample))
        #expect(frame.image.width == 37 && frame.image.height == 11)
        #expect(frame.windowSize == CGSize(width: 18.5, height: 5.5))
        let pixel = try #require(frame.image.cropping(to: CGRect(x: 1, y: 10, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(rgba == [200, 20, 10, 255])
    }

    @Test func aMissingRectangleIsNotReplaced() throws {
        let frame = try #require(LiveCaptureSystem.frame(from: buffer(width: 8, height: 8, screenRect: nil)))
        #expect(frame.windowSize == nil)
    }
}

struct ChangeDuringCaptureTests {
    enum Change: CaseIterable {
        case closed, processReplaced, leaseEnded, resized, hidden

        var expected: CaptureError {
            switch self {
            case .closed, .processReplaced, .leaseEnded: .leaseLost
            case .resized: .geometryUncertain
            case .hidden: .notOnScreen
            }
        }

        func apply(to desk: Desk) {
            desk.set { state in
                let size = CGSize(width: 800, height: 600)
                switch self {
                case .closed: state.facts[Desk.window] = nil
                case .processReplaced: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: true, process: ProcessStart(seconds: 1, microseconds: 1))
                case .leaseEnded: state.isLeased = false
                case .resized:
                    state.facts[Desk.window] = WindowFacts(size: CGSize(width: 801, height: 600), isOnScreen: true, process: Desk.process)
                case .hidden: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: false, process: Desk.process)
                }
            }
        }
    }

    /// The third lookup comes after the image was taken, the fourth after it was encoded.
    @Test(arguments: Change.allCases, [Step.listing, .lookup(2), .imaging, .lookup(3), .encoding, .lookup(4)])
    func noImageIsReturned(change: Change, step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in change.apply(to: desk) }
        #expect(try await rig.error() == change.expected)
        let expectedCaptures = step == .listing || step == .lookup(2) ? 0 : 1
        #expect(rig.desk.get(\.captured).count == expectedCaptures)
    }

    /// The lookup before the question still said that all was well.
    @Test(arguments: Change.allCases, [2, 3, 4])
    func aLookupThatGrewOldDuringASlowLeaseQuestionIsMadeAgain(change: Change, question: Int) async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(question)) { [desk = rig.desk, clock = rig.clock] in
            change.apply(to: desk)
            clock.advance(by: .milliseconds(101))
        }
        #expect(try await rig.error() == change.expected)
    }

    /// Both answers said that all was well; the time is read right after them.
    @Test(arguments: Change.allCases)
    func answersThatGrewOldOnTheWayToTheCallerAreAskedForAgain(change: Change) async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(4)) { [desk = rig.desk, clock = rig.clock] in
            clock.duringRead(1) {
                change.apply(to: desk)
                clock.advance(by: .milliseconds(101))
            }
        }
        #expect(try await rig.error() == change.expected)
    }

    @Test func nothingIsDoneAfterWindowAndLeaseWereAskedForLast() async throws {
        let rig = Rig()
        _ = try await rig.result().get()
        #expect(rig.desk.get(\.steps).suffix(3) == [.encoding, .lookup(4), .leaseQuestion(4)])
    }

    @Test(arguments: [Change.closed, .leaseEnded, .hidden])
    func nothingIsAskedOfCaptureKitWhenItHappenedBefore(change: Change) async throws {
        let rig = Rig()
        change.apply(to: rig.desk)
        #expect(try await rig.error() == change.expected)
        #expect(rig.desk.get(\.listings) == 0)
    }

    @Test(arguments: [Step.listing, .imaging])
    func aCloseExplainsTheFailureItCauses(step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in
            Change.closed.apply(to: desk)
            desk.set {
                $0.listingError = CaptureError.unavailable
                $0.imageError = CaptureError.unavailable
            }
        }
        #expect(try await rig.error() == .leaseLost)
    }

    @Test(arguments: [true, false], [Step.lookup(2), .lookup(3), .lookup(4)])
    func aStartTimeMissingOnOneSideIsNotALostLease(isMissingFirst: Bool, step: Step) async throws {
        let rig = Rig()
        let missing = WindowFacts(size: CGSize(width: 800, height: 600), isOnScreen: true, process: nil)
        let known = WindowFacts(size: missing.size, isOnScreen: true, process: Desk.process)
        rig.desk.set { $0.facts[Desk.window] = isMissingFirst ? missing : known }
        rig.desk.during(step) { [desk = rig.desk] in
            desk.set { $0.facts[Desk.window] = isMissingFirst ? known : missing }
        }
        #expect(try await rig.error() == .unavailable)
    }

    @Test func aStartTimeThatIsNeverKnownDoesNotPreventACapture() async throws {
        let rig = Rig()
        rig.desk.set { $0.facts[Desk.window] = WindowFacts(size: CGSize(width: 800, height: 600), isOnScreen: true, process: nil) }
        _ = try await rig.result().get()
    }

    @Test func aFailureWithoutACloseIsUnavailable() async throws {
        let rig = Rig()
        rig.desk.set { $0.imageError = LiveCaptureSystem.translate(CocoaError(.fileNoSuchFile)) }
        #expect(try await rig.error() == .unavailable)
    }
}

struct TimingTests {
    @Test(arguments: [Step.leaseQuestion(1), .listing, .leaseQuestion(2), .imaging, .leaseQuestion(3), .leaseQuestion(4)])
    func aHungStepEndsAtTheDeadlineAndBlocksNoOtherWindow(step: Step) async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(step)
        defer { release.fire() }
        let hung = rig.start()
        try await within { await entered.wait() }

        rig.desk.set { $0.hooks = [:] }
        _ = try await rig.result(Desk.neighbor).get()

        rig.clock.advance(by: timeout)
        #expect(try await within { await hung.value }.error == .deadline)
    }

    /// In each step, as many calls block as Swift's pool has threads. If they ran there, nothing
    /// else could, not even the limit of `within`, so the way out runs on a queue of its own.
    /// Serialized, because Dispatch has a limit of blocked threads too.
    @Test(.serialized, arguments: ["lookup", "permission", "listing", "filter", "imaging", "encoding"])
    func blockedCallsDoNotHoldBackTheDeadline(kind: String) async throws {
        let rig = Rig()
        let count = ProcessInfo.processInfo.activeProcessorCount
        let windows = (1...count).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows
        }
        let allEntered = Signal()
        let gate = DispatchSemaphore(value: 0)
        let starved = Signal()
        let wayOut = DispatchWorkItem { [starved] in
            starved.fire()
            for _ in windows { gate.signal() }
        }
        DispatchQueue(label: "way out").asyncAfter(deadline: .now() + 10, execute: wayOut)
        defer {
            wayOut.cancel()
            for _ in windows { gate.signal() }
        }
        let steps: [Step] = switch kind {
        case "lookup": (1...count).map { .lookup($0) }
        case "permission": (1...count).map { .permission($0) }
        case "listing": [.listing]
        case "filter": [.filter]
        case "imaging": [.imaging]
        default: [.encoding]
        }
        let arrivals = Arrivals(count, allEntered)
        for step in steps {
            rig.desk.during(step) {
                arrivals.arrive()
                gate.wait()
            }
        }
        // Each window has a capture object of its own, so that no limit is below the number of cores.
        let hung = windows.map { Rig(rig.desk, clock: rig.clock).start($0) }
        try await within { await allEntered.wait() }
        rig.clock.advance(by: timeout)
        for capture in hung { #expect(try await within { await capture.value }.error == .deadline) }
        #expect(!starved.hasFired)
    }

    @Test func aResultReadyAtTheDeadlineIsDroppedEvenWhenTheTimerIsLate() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        try await rig.clock.waitForSleeper()
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in clock.advance(by: timeout, wakingSleepers: false) }
        release.fire()
        #expect(try await within { await task.value }.error == .deadline)
    }

    /// The answers are still fresh, so only the deadline speaks against the return.
    @Test func theDeadlineCanPassOnTheWayToTheCaller() async throws {
        let rig = Rig()
        let step = WindowCapture.maxAnswerAge / 2
        rig.desk.during(.encoding) { [clock = rig.clock] in clock.advance(by: timeout - step, wakingSleepers: false) }
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in
            clock.duringRead(1) { clock.advance(by: step, wakingSleepers: false) }
        }
        #expect(try await rig.error() == .deadline)
    }

    @Test func aListThatArrivesBeforeALateTimerStartsNoCapture() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        try await rig.clock.waitForSleeper()
        rig.desk.during(.listing) { [clock = rig.clock] in clock.advance(by: timeout, wakingSleepers: false) }
        release.fire()
        #expect(try await within { await task.value }.error == .deadline)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func aListThatArrivesLateStartsNoCapture() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.listing)
        let ended = Signal()
        let hung = rig.start(ended: ended)
        try await within { await entered.wait() }
        rig.clock.advance(by: timeout)
        #expect(try await within { await hung.value }.error == .deadline)
        release.fire()
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test(arguments: [Step.listing, .imaging, .leaseQuestion(3), .leaseQuestion(4)])
    func cancellingEndsAHungCaptureAtOnce(step: Step) async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(step)
        defer { release.fire() }
        let hung = rig.start()
        try await within { await entered.wait() }
        hung.cancel()
        #expect(try await within { await hung.value }.error == .cancelled)
    }

    /// The time is read once by the last check and once more right before the return.
    @Test func aCancellationAfterTheLastAnswerStillCounts() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in clock.duringRead(2) { task.cancel() } }
        release.fire()
        #expect(try await within { await task.value }.error == .cancelled)
    }

    @Test func workGivenUpOnDuringALeaseQuestionGoesNoFurther() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(2))
        let ended = Signal()
        let task = rig.start(ended: ended)
        try await within { await entered.wait() }
        task.cancel()
        #expect(try await within { await task.value }.error == .cancelled)
        release.fire()
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.steps).last == .leaseQuestion(2))
    }

    @Test(arguments: [1, 2])
    func workGivenUpOnDuringAPermissionCheckGoesNoFurther(number: Int) async throws {
        let rig = Rig()
        let (entered, ended) = (Signal(), Signal())
        let gate = DispatchSemaphore(value: 0)
        rig.desk.during(.permission(number)) {
            entered.fire()
            gate.wait()
        }
        let task = rig.start(ended: ended)
        try await within { await entered.wait() }
        task.cancel()
        let error = try? await within { await task.value }.error
        gate.signal()
        #expect(error == .cancelled)
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.steps).last == .permission(number))
    }

    @Test func twoCapturesOfOneWindowRunAtOnceAndAThirdIsRefused() async throws {
        let rig = Rig()
        let both = [Signal(), Signal()]
        let release = Signal()
        rig.desk.during(.imaging) { [desk = rig.desk] in
            both[min(desk.get(\.captured).count, 2) - 1].fire()
            await release.wait()
        }
        let first = rig.start()
        try await within { await both[0].wait() }
        let second = rig.start()
        try await within { await both[1].wait() }
        #expect(try await rig.error() == .busy)
        release.fire()
        _ = try await within { await first.value }.get()
        _ = try await within { await second.value }.get()
    }

    /// Each capture asks for the lease four times, the last time after everything else.
    @Test(arguments: [false, true], [false, true])
    func capturesGivenUpOnCountUntilTheyReturn(duringLastQuestion: Bool, isCancelled: Bool) async throws {
        let rig = Rig()
        let release = Signal()
        defer { release.fire() }
        let ends = (0..<WindowCapture.maxPendingPerWindow).map { _ in Signal() }
        for (index, ended) in ends.enumerated() {
            let entered = Signal()
            rig.desk.during(duringLastQuestion ? .leaseQuestion(4 * (index + 1)) : .imaging) {
                entered.fire()
                await release.wait()
            }
            let hung = rig.start(ended: ended)
            try await within { await entered.wait() }
            if isCancelled { hung.cancel() } else { rig.clock.advance(by: timeout) }
            #expect(try await within { await hung.value }.error == (isCancelled ? .cancelled : .deadline))
        }
        #expect(try await rig.error() == .busy)
        rig.desk.set { $0.hooks = [:] }
        _ = try await rig.result(Desk.neighbor).get()

        release.fire()
        for ended in ends { try await within { await ended.wait() } }
        _ = try await rig.result().get()
    }

    /// Four windows hang twice, then eight more hang once. All of it happens twice, which needs every
    /// place of the first round again.
    @Test func hungWindowsAreLimitedInTotalAndLeavePlacesForOthers() async throws {
        let rig = Rig()
        let windows = (1...13).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows
        }
        for _ in 0..<2 {
            let release = Signal()
            defer { release.fire() }
            var ends: [Signal] = []
            func hang(_ targets: [WindowRef]) async throws {
                let entered = Signal()
                let arrivals = Arrivals(targets.count, entered)
                rig.desk.during(.imaging) {
                    arrivals.arrive()
                    await release.wait()
                }
                let hung = targets.map { window in
                    ends.append(Signal())
                    return rig.start(window, ended: ends[ends.count - 1])
                }
                try await within { await entered.wait() }
                rig.clock.advance(by: timeout)
                for capture in hung { #expect(try await within { await capture.value }.error == .deadline) }
                rig.desk.set { $0.hooks = [:] }
            }

            try await hang(Array(windows[0..<4] + windows[0..<4]))
            _ = try await rig.result(windows[12]).get()
            try await hang(Array(windows[4..<5]))
            #expect(try await rig.error(windows[4]) == .busy)
            _ = try await rig.result(windows[12]).get()
            try await hang(Array(windows[5..<12]))
            #expect(try await rig.error(windows[12]) == .overloaded)
            #expect(try await rig.error(windows[11]) == .busy)

            release.fire()
            for ended in ends { try await within { await ended.wait() } }
            _ = try await rig.result(windows[12]).get()
        }
    }

    /// One round more than there are places in total.
    @Test func aCaptureThatEndedNoLongerCounts() async throws {
        let rig = Rig(Desk(size: CGSize(width: 40, height: 30)))
        for _ in 0...WindowCapture.maxPending { _ = try await rig.result().get() }
        rig.desk.set { $0.imageError = CaptureError.unavailable }
        for _ in 0...WindowCapture.maxPending { #expect(try await rig.error() == .unavailable) }
    }
}

struct PrivacyTests {
    @Test func theSystemIsAskedForTheWindowFrameAlone() {
        let configuration = LiveCaptureSystem.configuration(width: 1602, height: 901)
        #expect(configuration.width == 1602 && configuration.height == 901)
        #expect(configuration.scalesToFit && !configuration.preservesAspectRatio)
        #expect(configuration.ignoreShadowsSingleWindow && configuration.ignoreGlobalClipSingleWindow)
        #expect(!configuration.includeChildWindows && !configuration.showsCursor)
        #expect(configuration.captureResolution == .best && !configuration.shouldBeOpaque)
        #expect(configuration.pixelFormat == kCVPixelFormatType_32BGRA)
    }

    @Test func descriptionsDoNotContainThePicture() async throws {
        let image = try await Rig().result().get()
        var dumped = ""
        dump(image, to: &dumped)
        #expect(!dumped.contains("bytes") && !"\(image)".contains("bytes"))
        #expect(Mirror(reflecting: image).children.allSatisfy { !($0.value is Data) })
    }
}
