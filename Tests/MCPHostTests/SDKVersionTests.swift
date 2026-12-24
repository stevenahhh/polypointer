import MCP
import Testing
@testable import MCPHost

@Test func pinnedSDKSpeaksTheCurrentHandshakeRevision() {
    #expect(Version.handshake.first == Version.v2025_11_25)
    #expect(Version.supported.contains("2025-11-25"))
}
