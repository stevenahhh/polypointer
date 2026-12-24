import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Testing
@testable import CDPDriver

/// Pages that try to get a press, a proof or a password they must not get, in a real browser. See
/// `HeadlessTests` for how to run them.
@Suite(.serialized, .enabled(if: headlessShell != nil))
struct HostilePageTests {
    private typealias Live = HeadlessTests.Live

    /// A payment form far from the element under test. `out` says what the page did.
    private static let payment = """
        <form id=pay method=post onsubmit="event.preventDefault();out.textContent='PAID'"></form>
        """
    private static func on(_ html: String, _ body: (Live) async throws -> Void) async throws {
        let live = try await Live(html: """
            <!doctype html><meta charset=utf-8><title>Hostile</title><body style="margin:0"><style>.at{position:absolute;left:10px;top:100px}</style>
            <p style="position:absolute;left:600px;top:0">ready</p><p id=out style="position:absolute;left:600px;top:40px">nothing</p>\(html)
            """)
        do {
            try await body(live)
        } catch {
            try await live.finish()
            throw error
        }
        try await live.finish()
    }

    private static func isUnpaid(_ live: Live) async throws -> Bool { try await live.page("out.textContent") == "nothing" }

    // MARK: What the reader sees

    @Test(arguments: ["harmless", "parentNode", "getAttribute", "elements"])
    func fieldNamesDoNotHideHandlers(name: String) async throws {
        try await Self.on("""
            <div id=wrap><form id=f onsubmit="return false"><button type=button class=at>Quiet</button></form></div>
            <div><input name=\(name) form=f style="position:absolute;top:300px"></div><script>wrap.addEventListener('click',()=>{})</script>
            """) { live in
            let quiet = try await live.element("Quiet")
            let signals = try #require(await live.driver.signals(for: .element(quiet.ref), in: live.window))
            #expect(signals.clickHandlers == .onAncestor && signals.form != nil)
        }
    }
}
