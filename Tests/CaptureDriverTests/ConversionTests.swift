import CoreGraphics
import SeatCore
import Testing
@testable import CaptureDriver

struct ConversionTests {
    /// The scales are what the system may pick: 1, 2, scaled modes, and any of them for a window on
    /// two displays. The sizes include windows that must be reduced and sizes with half points. One after
    /// another, because together their pictures take hundreds of megabytes.
    @Test(.serialized, arguments: [1.0, 1.5, 2.0, 3.0], [
        CGSize(width: 800, height: 600), CGSize(width: 1001, height: 733), CGSize(width: 640.5, height: 480.5),
        CGSize(width: 3001, height: 1999), CGSize(width: 5120, height: 2880), CGSize(width: 401, height: 4999),
    ])
    func markerIsFoundWithinOnePoint(pixelsPerPoint: Double, size: CGSize) async throws {
        let image = try await Rig(Desk(size: size, pixelsPerPoint: pixelsPerPoint)).result().get()
        let center = try #require(markerCenter(in: image.data))
        let point = CGPoint(x: center.x / image.scale, y: center.y / image.scale)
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

    /// macOS 27.3 attaches no rectangle to a single picture.
    @Test func aPictureWithoutARectangleIsReturned() async throws {
        let rig = Rig()
        rig.desk.set { $0.capturedSize = nil }
        _ = try await rig.result().get()
    }

    /// As after a resize that is taken back before the next lookup, if the system says so.
    @Test(arguments: [CGSize(width: 1600, height: 1200), CGSize(width: 800, height: 601)])
    func aPictureOfAnotherWindowSizeIsRefused(captured: CGSize) async throws {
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

    /// Unlike a shadow, that can be over with the next picture.
    @Test func aPictureInWhichNothingWasDrawnMayBeTriedAgain() async throws {
        let rig = Rig()
        rig.desk.set { $0.opacity = 0 }
        #expect(try await rig.error() == .unavailable)
    }

    /// Content that was not stretched over the whole picture leaves a gap at one side.
    @Test(arguments: 0..<4)
    func aPictureWithAGapAtOneSideIsRefused(side: Int) async throws {
        let rig = Rig()
        let margins = (0..<4).map { $0 == side ? 40.0 : 0.0 }
        rig.desk.set { $0.margins = (margins[0], margins[1], margins[2], margins[3]) }
        #expect(try await rig.error() == .borderEmpty)
    }

    @Test func aTranslucentWindowIsNotTakenForAShadow() async throws {
        let rig = Rig()
        rig.desk.set { $0.opacity = 0.2 }
        _ = try await rig.result().get()
    }
}
