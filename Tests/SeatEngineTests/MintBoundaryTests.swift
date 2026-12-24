import Foundation
import Testing

/// Within one package the compiler lets any target opt into the PermitMint SPI, so this check
/// keeps it confined to SeatCore (which declares it) and SeatEngine (which mints). No other file
/// may contain the name at all, not even in a comment, so no spelling of the import can hide it.
private func usesPermitMint(_ source: String) -> Bool { source.contains("PermitMint") }

@Test(arguments: [
    "@_spi(PermitMint) import SeatCore",
    "@_spi(PermitMint) internal import SeatCore",
    "@_spi(PermitMint) public import SeatCore",
    "@_spi(PermitMint) package import SeatCore",
    "@_spi(PermitMint) @preconcurrency import SeatCore",
    "@preconcurrency @_spi(PermitMint) internal import SeatCore",
    "@_spi(PermitMint)\n@preconcurrency\nimport SeatCore",
    "@_spi(Other) @_spi(PermitMint) import SeatCore",
    "@_spi( PermitMint ) @testable import SeatCore",
    "@_spi(`PermitMint`) import SeatCore",
    "@_spi(/* x */PermitMint) import SeatCore",
])
func everyImportFormOfThePermitMintSPIIsDetected(source: String) {
    #expect(usesPermitMint(source))
}

@Test func onlySeatCoreAndSeatEngineUseThePermitMintSPI() throws {
    let sources = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources")
    let root = sources.path(percentEncoded: false)
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var users: [String] = []
    for case let url as URL in files where !url.hasDirectoryPath {
        if usesPermitMint(String(decoding: try Data(contentsOf: url), as: UTF8.self)) {
            users.append(String(url.path(percentEncoded: false).dropFirst(root.count)).trimmingPrefix("/").description)
        }
    }
    #expect(users.contains { $0.hasPrefix("SeatEngine/") })
    #expect(users.allSatisfy { $0.hasPrefix("SeatEngine/") || $0.hasPrefix("SeatCore/") }, "\(users)")
}
