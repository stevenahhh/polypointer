import AppKit
import MCPHost
import SeatCore
import SeatEngine
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// Who may connect, and what the person is asked.
@MainActor
@Suite struct ConnectionTests {
    @Test func thePersonIsAskedAboutTheProgramAndCanLetItIn() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try Agent(path: app.socket)
        async let refusal = agent.initialize()
        let subject = try await app.answer(.approve)
        #expect(subject == .newApp(ConnectingApp(FakePeers.app(TestApp.agentIdentity))))
        #expect(try await refusal == nil)
        #expect(try await agent.call("windows_list")["windows"] != nil)
        await app.stop()
    }

    @Test func aDenialIsRememberedAndOtherProgramsOfTheTeamAreOnHold() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try Agent(path: app.socket)
        async let refusal = agent.initialize()
        _ = try await app.answer(.deny)
        #expect(try await refusal == "The person did not allow this program to connect.")

        #expect(try await Agent(path: app.socket).initialize() == "The person did not allow this program to connect.")
        app.peers.next(.team(identifier: "com.example.other", team: "TEAM1"))
        let held = try #require(try await Agent(path: app.socket).initialize())
        #expect(held.hasPrefix("The person was not asked"))
        await app.stop()
    }

    private static let answered = "Apps That Asked to Connect"

    /// Presses what stands below the app in the menu, once it is there.
    private static func press(_ title: String, in app: TestApp) async throws {
        func item() -> NSMenuItem? {
            app.overlay.menu.menu.items.first { $0.title == answered }?.submenu?.items.first { $0.title == title }
        }
        try await eventually("the menu offers it") { item() != nil }
        let found = try #require(item())
        _ = found.target?.perform(found.action, with: found)
    }

    @Test func thePersonCanStopAllowingAnApp() async throws {
        let app = try TestApp()
        try await app.start()
        _ = try await app.agent()
        try await Self.press("Stop Allowing", in: app)
        try await eventually("its agent is gone") { await app.host.snapshot().seats.isEmpty }
        #expect(try await Agent(path: app.socket).initialize() == "The person did not allow this program to connect.")
        // It asks only after the person wants that.
        #expect(app.surface.current == nil)
        try await Self.press("Ask Again Next Time", in: app)
        try await eventually("nobody is listed any more") { !app.overlay.menu.menu.items.contains { $0.title == Self.answered } }
        _ = try await app.agent()
        await app.stop()
    }

    /// Without waiting for the pause that follows a denial.
    @Test func aDeniedAppIsAskedAboutAgainWhenThePersonWantsIt() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try Agent(path: app.socket)
        async let refusal = agent.initialize()
        _ = try await app.answer(.deny)
        #expect(try await refusal != nil)
        try await Self.press("Ask Again Next Time", in: app)
        try await eventually("nobody is listed any more") { !app.overlay.menu.menu.items.contains { $0.title == Self.answered } }
        _ = try await app.agent()
        await app.stop()
    }

    @Test func aQuestionThatEndsWithoutAnAnswerIsNotADenial() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try Agent(path: app.socket)
        async let refusal = agent.initialize()
        try await eventually("the person is asked") { app.surface.current != nil }
        app.composition.stopAll()
        #expect(try await refusal == "The person did not answer the connection request in time.")
        await app.stop()
    }

    @Test(arguments: [
        (.apple(identifier: "a"), .apple(identifier: "a")), (.team(identifier: "a", team: "T"), .team(identifier: "a", team: "T")),
        (.program(hash: "h"), .unproven),
    ] as [(LaunchIdentity, ProgramSigner)])
    func thePromptSaysWhoSignedTheProgram(_ identity: LaunchIdentity, _ signer: ProgramSigner) {
        let app = ConnectingApp(FakePeers.app(identity))
        #expect(app == ConnectingApp(signer: signer, claimedName: "Agent", path: "/Applications/Agent.app"))
    }

    @Test(arguments: [(.notSigned, "no developer signature"), (.notHardened, "use the permissions")] as [(HostRefusal, String)])
    func anAppThatMustNotLetAnybodyConnectSaysWhy(_ refusal: HostRefusal, _ why: String) async throws {
        let app = try TestApp(refusal: refusal)
        await app.composition.start()
        #expect(app.composition.menu.connections == .refused(refusal))
        #expect(!FileManager.default.fileExists(atPath: app.socket))
        let status = app.overlay.menu.menu.items[0]
        #expect(status.title == "Agents cannot connect" && status.subtitle?.contains(why) == true)
        await app.stop()
    }
}
