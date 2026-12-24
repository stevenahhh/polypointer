import Foundation
import Testing

/// Within one package the compiler lets any target opt into the PermitMint SPI, so this check
/// keeps the minting import confined to SeatEngine.
@Test func onlySeatEngineImportsThePermitMintSPI() throws {
    let sources = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources")
    let pattern = try Regex(#"@_spi\(PermitMint\)\s+(@testable\s+)?import\b"#)
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var importers: [String] = []
    for case let url as URL in files where url.pathExtension == "swift" {
        if try String(contentsOf: url, encoding: .utf8).contains(pattern) {
            importers.append(String(url.path(percentEncoded: false).dropFirst(sources.path(percentEncoded: false).count)))
        }
    }
    #expect(!importers.isEmpty)
    #expect(importers.allSatisfy { $0.hasPrefix("/SeatEngine/") || $0.hasPrefix("SeatEngine/") }, "\(importers)")
}
