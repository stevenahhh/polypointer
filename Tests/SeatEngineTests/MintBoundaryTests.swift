import Foundation
import Testing

/// Within one package the compiler lets any target opt into the PermitMint SPI, so this check
/// keeps it confined to SeatCore (which declares it) and SeatEngine (which mints). It matches the
/// `@_spi(...)` attribute itself, so access modifiers, other attributes, line breaks and several
/// SPI names around an import cannot hide it.
private func usesPermitMint(_ source: String) -> Bool {
    let attribute = /@_spi\s*\(([^)]*)\)/
    return source.matches(of: attribute).contains { match in
        match.output.1.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "PermitMint" }
    }
}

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
])
func everyImportFormOfThePermitMintSPIIsDetected(source: String) {
    #expect(usesPermitMint(source))
}

@Test func otherSPINamesAreNotMistakenForPermitMint() {
    #expect(!usesPermitMint("@_spi(PermitMintable) import SeatCore\nimport SeatCore"))
}

@Test func onlySeatCoreAndSeatEngineUseThePermitMintSPI() throws {
    let sources = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources")
    let root = sources.path(percentEncoded: false)
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var users: [String] = []
    for case let url as URL in files where url.pathExtension == "swift" {
        if usesPermitMint(try String(contentsOf: url, encoding: .utf8)) {
            users.append(String(url.path(percentEncoded: false).dropFirst(root.count)).trimmingPrefix("/").description)
        }
    }
    #expect(users.contains { $0.hasPrefix("SeatEngine/") })
    #expect(users.allSatisfy { $0.hasPrefix("SeatEngine/") || $0.hasPrefix("SeatCore/") }, "\(users)")
}
