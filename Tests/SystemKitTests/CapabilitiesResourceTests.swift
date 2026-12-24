import Foundation
import Testing
@testable import SystemKit

@Test func bundledCapabilitiesHoldNoMeasuredBuildYet() throws {
    let url = try #require(Bundle.module.url(forResource: "capabilities", withExtension: "json"))
    let report = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    let builds = try #require(report as? [String: Any])
    #expect(builds.isEmpty)
}
