import Foundation
import Testing
@testable import OverlayUI

@Test func stopAllIsLocalizedInEnglishAndKorean() throws {
    #expect(Set(Bundle.module.localizations).isSuperset(of: ["en", "ko"]))
    let english = try #require(Bundle.module.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
    let korean = try #require(Bundle.module.path(forResource: "ko", ofType: "lproj").flatMap(Bundle.init(path:)))
    let key = "menu.stopAll"
    #expect(english.localizedString(forKey: key, value: nil, table: nil) == "Stop All Agents")
    #expect(korean.localizedString(forKey: key, value: nil, table: nil) == "모든 에이전트 정지")
}
