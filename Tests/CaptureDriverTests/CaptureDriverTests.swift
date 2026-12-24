import CoreGraphics
import Dispatch
import Foundation
import ScreenCaptureKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import CaptureDriver

private let timeout = Duration.seconds(5)

/// Fires when its last owner lets go of it.
private final class Lifetime: Sendable {
    private let ended: Signal

    init(_ ended: Signal) { self.ended = ended }
    deinit { ended.fire() }
}

private struct Rig: Sendable {
    let desk: Desk
    let clock = FakeClock()
    let capture: WindowCapture

    init(_ desk: Desk = Desk(), ownPID: Int32 = 1) {
        self.desk = desk
        capture = WindowCapture(screen: desk, lookup: desk, clock: clock, timeout: timeout, ownPID: ownPID)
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
                case .processReplaced: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: true, process: 2)
                case .leaseEnded: state.isLeased = false
                case .resized:
                    state.facts[Desk.window] = WindowFacts(size: CGSize(width: 801, height: 600), isOnScreen: true, process: 1)
                case .hidden: state.facts[Desk.window] = WindowFacts(size: size, isOnScreen: false, process: 1)
                }
            }
        }
    }

    /// The third lookup comes after the image was taken and encoded.
    @Test(arguments: Change.allCases, [Step.listing, .lookup(2), .imaging, .lookup(3)])
    func noImageIsReturned(change: Change, step: Step) async throws {
        let rig = Rig()
        rig.desk.during(step) { [desk = rig.desk] in change.apply(to: desk) }
        #expect(try await rig.error() == change.expected)
        let expectedCaptures = step == .imaging || step == .lookup(3) ? 1 : 0
        #expect(rig.desk.get(\.captured).count == expectedCaptures)
    }

    /// The lookup before the question still said that all was well.
    @Test(arguments: Change.allCases, [2, 3])
    func aLookupThatGrewOldDuringASlowLeaseQuestionIsMadeAgain(change: Change, question: Int) async throws {
        let rig = Rig()
        rig.desk.during(.leaseQuestion(question)) { [desk = rig.desk, clock = rig.clock] in
            change.apply(to: desk)
            clock.advance(by: WindowCapture.maxAnswerAge + .milliseconds(1))
        }
        #expect(try await rig.error() == change.expected)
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

    @Test func aFailureWithoutACloseIsUnavailable() async throws {
        let rig = Rig()
        rig.desk.set { $0.imageError = CocoaError(.fileNoSuchFile) }
        #expect(try await rig.error() == .unavailable)
    }
}

struct TimingTests {
    @Test(arguments: [Step.leaseQuestion(1), .listing, .leaseQuestion(2), .imaging, .leaseQuestion(3)])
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

    /// As many lookups block as Swift's pool has threads. If they ran there, nothing else could, not
    /// even the limit of `within`, so the way out runs on a queue of its own.
    @Test func blockedLookupsDoNotHoldBackTheDeadline() async throws {
        let rig = Rig()
        let numbers = 1...ProcessInfo.processInfo.activeProcessorCount
        let entered = numbers.map { _ in Signal() }
        let gate = DispatchSemaphore(value: 0)
        let starved = Signal()
        let wayOut = DispatchWorkItem { [starved] in
            starved.fire()
            for _ in numbers { gate.signal() }
        }
        DispatchQueue(label: "way out").asyncAfter(deadline: .now() + 10, execute: wayOut)
        defer {
            wayOut.cancel()
            for _ in numbers { gate.signal() }
        }
        for number in numbers {
            rig.desk.during(.lookup(number)) {
                entered[number - 1].fire()
                gate.wait()
            }
        }
        let hung = numbers.map { rig.start(WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0))) }
        for signal in entered { try await within { await signal.wait() } }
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
        rig.desk.during(.leaseQuestion(3)) { [clock = rig.clock] in clock.advance(by: timeout, wakingSleepers: false) }
        release.fire()
        #expect(try await within { await task.value }.error == .deadline)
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

    @Test(arguments: [Step.listing, .imaging, .leaseQuestion(3)])
    func cancellingEndsAHungCaptureAtOnce(step: Step) async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(step)
        defer { release.fire() }
        let hung = rig.start()
        try await within { await entered.wait() }
        hung.cancel()
        #expect(try await within { await hung.value }.error == .cancelled)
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

    @Test func capturesGivenUpOnCountUntilTheyReturn() async throws {
        let rig = Rig()
        let release = Signal()
        defer { release.fire() }
        let ends = (0..<WindowCapture.maxPendingPerWindow).map { _ in Signal() }
        for ended in ends {
            let entered = Signal()
            rig.desk.during(.imaging) {
                entered.fire()
                await release.wait()
            }
            let hung = rig.start(ended: ended)
            try await within { await entered.wait() }
            rig.clock.advance(by: timeout)
            #expect(try await within { await hung.value }.error == .deadline)
        }
        #expect(try await rig.error() == .busy)
        rig.desk.set { $0.hooks = [:] }
        _ = try await rig.result(Desk.neighbor).get()

        release.fire()
        for ended in ends { try await within { await ended.wait() } }
        _ = try await rig.result().get()
    }

    @Test func aCaptureThatEndedNoLongerCounts() async throws {
        let rig = Rig()
        for _ in 0...WindowCapture.maxPendingPerWindow { _ = try await rig.result().get() }
        rig.desk.set { $0.imageError = CaptureError.unavailable }
        for _ in 0...WindowCapture.maxPendingPerWindow { #expect(try await rig.error() == .unavailable) }
    }
}

struct PrivacyTests {
    @Test func theSystemIsAskedForTheWindowFrameAlone() {
        let configuration = LiveCaptureSystem.configuration(width: 1602, height: 901)
        #expect(configuration.width == 1602 && configuration.height == 901)
        #expect(configuration.scalesToFit && !configuration.preservesAspectRatio)
        #expect(configuration.ignoreShadowsSingleWindow && configuration.ignoreGlobalClipSingleWindow)
        #expect(!configuration.includeChildWindows && !configuration.showsCursor)
    }

    @Test func descriptionsDoNotContainThePicture() async throws {
        let image = try await Rig().result().get()
        var dumped = ""
        dump(image, to: &dumped)
        #expect(!dumped.contains("bytes") && !"\(image)".contains("bytes"))
        #expect(Mirror(reflecting: image).children.allSatisfy { !($0.value is Data) })
    }
}
