import Foundation
import Testing
@testable import SeatEngine

@Test func bundledDenyListCoversProtectedApps() throws {
    struct DenyList: Decodable { let bundleIdentifiers: [String] }
    let url = try #require(Bundle.module.url(forResource: "lease-deny-list", withExtension: "json"))
    let list = try JSONDecoder().decode(DenyList.self, from: Data(contentsOf: url))
    let required: Set = [
        "local.polypointer.app", "com.apple.loginwindow", "com.apple.SecurityAgent",
        "com.apple.systempreferences", "com.apple.keychainaccess",
    ]
    #expect(required.isSubset(of: Set(list.bundleIdentifiers)))
    #expect(Set(list.bundleIdentifiers).count == list.bundleIdentifiers.count)
}

@Test func denyListAnswersForListedOtherAndUnidentifiedApps() throws {
    let list = try LeaseDenyList.bundled()
    #expect(list.denies("com.apple.keychainaccess"))
    #expect(!list.denies("com.example.editor"))
    #expect(list.denies(nil))
}
