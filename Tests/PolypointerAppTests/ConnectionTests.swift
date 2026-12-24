import Foundation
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

    @Test func withoutATeamSignatureNobodyCanConnectAndTheMenuSaysWhy() async throws {
        let app = try TestApp(isSigned: false)
        await app.composition.start()
        #expect(app.composition.menu.connections == .notSigned)
        #expect(!FileManager.default.fileExists(atPath: app.socket))
        #expect(app.menuTitles.contains("Agents cannot connect"))
        await app.stop()
    }

    @Test func aSecondAppSaysThatAnotherOneIsRunning() async throws {
        let app = try TestApp()
        try await app.start()
        await app.composition.start()
        #expect(app.composition.menu.connections == .failed(.hostAlreadyRunning))
        #expect(app.menuTitles.contains("Agents cannot connect"))
        await app.stop()
    }
}
