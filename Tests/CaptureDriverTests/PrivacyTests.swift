import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import CaptureDriver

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
