import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SeatCore
import Synchronization
import Testing
@testable @_spi(CaptureProbe) import CaptureDriver

struct CaptureProbeTests {
    private func measure(_ desk: Desk) async throws -> (Result<CapturedImage, CaptureError>, CaptureMeasurement) {
        let probe = CaptureProbe(lookup: desk, clock: FakeClock(), timeout: .seconds(5)) { _, _ in desk }
        return try await within { await probe.measuredCapture(Desk.window) { await desk.isLeased() } }
    }

    @Test func aGoodCaptureReportsWhatItSaw() async throws {
        let (result, seen) = try await measure(Desk())
        let image = try result.get()
        let size = CGSize(width: 800, height: 600)
        #expect(image.pixelWidth == 1600 && seen.askedPixels == CGSize(width: 1600, height: 1200))
        #expect([seen.windowSize, seen.listedSize, seen.contentSize, seen.capturedSize] == [size, size, size, size])
        #expect(seen.pixelsPerPoint == 2 && seen.borderAlpha == [255, 255, 255, 255])
        #expect(seen.callsIntoCaptureKit == 2 && seen.questions == 4 && seen.answerAge == .zero)
        #expect(try #require(seen.pictureStart) <= #require(seen.pictureEnd))
        #expect(seen.error == nil && seen.refusal == nil)
    }

    /// The second lookup comes right before the picture and the third right after it.
    @Test func theLookupsAroundThePictureAreTimed() async throws {
        let desk = Desk(), listed = Mutex<UInt64>(0), last = Mutex<UInt64>(0)
        desk.during(.listing) { listed.withLock { $0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) } }
        desk.during(.lookup(4)) { last.withLock { $0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) } }
        let seen = try await measure(desk).1
        let before = try #require(seen.lookupBeforePicture), after = try #require(seen.lookupAfterPicture)
        #expect(listed.withLock { $0 } <= before)
        #expect(try before <= #require(seen.pictureStart))
        #expect(try after >= #require(seen.pictureEnd))
        #expect(after <= last.withLock { $0 })
    }

    @Test(arguments: ["listing", "filter", "conversion", "pictureSize", "screenRect", "border"])
    func theRefusingCheckIsNamed(name: String) async throws {
        let refusal = try #require(CaptureMeasurement.Refusal(rawValue: name))
        let desk = Desk()
        desk.set { state in
            switch refusal {
            case .lookup, .notification: break
            case .listing: state.sharedSize.width += 1
            case .filter: state.contentSize.width += 1
            case .conversion: state.pixelsPerPoint = 0
            case .pictureSize: state.imageSizeOffset = 1
            case .screenRect: state.capturedSize?.height += 1
            case .border: state.margins = (9, 9, 9, 9)
            }
        }
        let (result, seen) = try await measure(desk)
        #expect(throws: CaptureError.self) { try result.get() }
        #expect(seen.refusal == refusal)
    }

    @Test func aResizeSeenByALookupIsNamed() async throws {
        let desk = Desk()
        desk.during(.listing) {
            desk.set { $0.facts[Desk.window] = WindowFacts(size: CGSize(width: 801, height: 600), isOnScreen: true, process: nil) }
        }
        desk.set { $0.facts[Desk.window] = WindowFacts(size: CGSize(width: 800, height: 600), isOnScreen: true, process: nil) }
        let (_, seen) = try await measure(desk)
        #expect(seen.error == .geometryUncertain && seen.refusal == .lookup)
    }

    @Test func aResizeThatOnlyTheAppReportsIsNamed() async throws {
        let desk = Desk()
        desk.during(.imaging) { desk.set { $0.facts[Desk.window]?.resizes += 1 } }
        let (_, seen) = try await measure(desk)
        #expect(seen.error == .geometryUncertain && seen.refusal == .notification)
    }

    @Test func withoutTheGrantNoCallIsCounted() async throws {
        let desk = Desk()
        desk.set { $0.isPermitted = false }
        let (_, seen) = try await measure(desk)
        #expect(seen.error == .permissionMissing && seen.callsIntoCaptureKit == 0)
    }

    @Test func onlyTheControlsAskForMoreAndTheChecksStayOn() async throws {
        let desk = Desk()
        desk.set { $0.margins = (9, 9, 9, 9) }
        let asked = Asked()
        let probe = CaptureProbe(lookup: desk, clock: FakeClock(), timeout: .seconds(5)) { control, _ in
            asked.controls.withLock { $0.append(control) }
            return desk
        }
        let seen = try await within { await probe.measureWithShadow(Desk.window) { true } }
        #expect(seen.error == .borderEmpty)
        _ = try await within { await probe.measuredCapture(Desk.window) { true } }
        desk.set { $0.margins = (0, 0, 0, 0) }
        let cursor = try await within { await probe.measureWithCursor(Desk.window, count: { $0.pixelWidth }) { true } }
        #expect(cursor.count == 1600 && cursor.seen.error == nil)
        #expect(asked.controls.withLock { $0 } == [.shadow, .none, .cursor])
    }

    @Test func theProductAsksForNeitherShadowNorCursor() {
        #expect(!LiveCaptureSystem().includesShadow && !LiveCaptureSystem().includesCursor)
    }

    @Test func callsThatNeverAnswerLimitLaterRuns() async throws {
        let (desk, clock, release) = (Desk(), FakeClock(), Signal())
        defer { release.fire() }
        let probe = CaptureProbe(lookup: desk, clock: clock, timeout: .seconds(5)) { _, _ in desk }
        for _ in 0..<WindowCapture.maxPendingPerWindow {
            let entered = Signal()
            desk.during(.imaging) {
                entered.fire()
                await release.wait()
            }
            let hung = Task { await probe.measuredCapture(Desk.window) { true }.1.error }
            try await within { await entered.wait() }
            clock.advance(by: .seconds(5))
            #expect(try await within { await hung.value } == .deadline)
        }
        let refused = try await within { await probe.measuredCapture(Desk.window) { true }.1 }
        #expect(refused.error == .busy && refused.callsIntoCaptureKit == 0)
    }

    private final class Asked: Sendable { let controls = Mutex<[CaptureProbe.Control]>([]) }

    @Test func theAttachmentsOfAFrameAreRead() throws {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &pixels)
        let made = try #require(pixels)
        let sample = try CMSampleBuffer(
            imageBuffer: made, formatDescription: CMVideoFormatDescription(imageBuffer: made),
            sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
        let list = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])
        list[0][SCStreamFrameInfo.screenRect.rawValue] = CGRect(x: 1, y: 2, width: 3, height: 4).dictionaryRepresentation
        list[0][SCStreamFrameInfo.contentRect.rawValue] = CGRect(x: 0, y: 0, width: 8, height: 8).dictionaryRepresentation
        list[0][SCStreamFrameInfo.contentScale.rawValue] = 0.5
        list[0][SCStreamFrameInfo.scaleFactor.rawValue] = 2.0
        list[0][SCStreamFrameInfo.status.rawValue] = SCFrameStatus.blank.rawValue
        let frame = CaptureMeasurement.Frame(sample)
        #expect(frame.screenRect == CGRect(x: 1, y: 2, width: 3, height: 4))
        #expect(frame.contentRect == CGRect(x: 0, y: 0, width: 8, height: 8))
        #expect(frame.contentScale == 0.5 && frame.scaleFactor == 2 && frame.status == SCFrameStatus.blank.rawValue)
        #expect(frame.keys?.count == 5)
    }

    /// The product must not measure; the compiler would let any target of the package do it.
    @Test func onlyCaptureDriverAndProbeDriverNameTheProbe() throws {
        let sources = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources")
        let root = sources.path(percentEncoded: false)
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var users: Set<String> = []
        for case let url as URL in files where !url.hasDirectoryPath {
            guard String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("CaptureProbe") else { continue }
            let path = url.path(percentEncoded: false).dropFirst(root.count).drop { $0 == "/" }
            users.insert(String(path.prefix { $0 != "/" }))
        }
        #expect(users.contains("CaptureDriver") && users.isSubset(of: ["CaptureDriver", "ProbeDriver"]))
    }
}
