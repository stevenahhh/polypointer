import Foundation
import MCP
import SeatCore
import Testing
@testable import MCPHost

/// These run the built relay, signed ad hoc in a temporary directory, against the real peer check.
@Suite struct RelayTests {
    @Test func theSignedRelayCarriesOnlyProtocolMessages() async throws {
        let relay = try await SignedRelay()
        let prompt = FakePrompt()
        let host = try await Host(peers: relay.verifier, prompt: prompt)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path)
        try run.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"],
        ]])
        try run.send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "windows_list", "arguments": [:]]])
        try await run.output.wait { $0.split(separator: "\n").count == 2 }
        run.endInput()
        #expect(try await run.exitCode() == 0)

        let messages = try run.output.value.split(separator: "\n").map {
            try #require(try JSONDecoder().decode(Value.self, from: Data($0.utf8)).objectValue)
        }
        #expect(messages.allSatisfy { $0["jsonrpc"] == "2.0" })
        #expect(Set(messages.compactMap { $0["id"]?.intValue }) == [1, 2])
        #expect(run.errors.value.isEmpty)
        // The launching app is this test process, found without asking the client.
        #expect(prompt.requests.value.map(\.app.path) == [try #require(Bundle.main.executableURL).resolvingSymlinksInPath().path])
        try await host.stop()
    }

    @Test func anUnsignedClientIsRefusedBeforeAnyCall() async throws {
        let prompt = FakePrompt()
        let relay = try await SignedRelay()
        let host = try await Host(peers: relay.verifier, prompt: prompt)
        let client = try host.client()
        #expect(try await client.refusal() == "Only the signed Polypointer relay may connect.")
        try await client.ended()

        // The same program with another signature is not the relay either.
        let forged = try await SignedRelay(identifier: "local.polypointer.other")
        let run = try RelayRun(forged.path, host.scratch.endpoint.path)
        #expect(try await run.exitCode() != 0)
        #expect(prompt.requests.value.isEmpty)
        #expect(host.events.value.isEmpty)
        try await host.stop()
    }

    @Test func aRelayWhoseLauncherExitedIsRefused() async throws {
        let relay = try await SignedRelay()
        let launcherExited = Signal()
        let prompt = FakePrompt()
        let host = try await Host(peers: DelayedVerifier(relay.verifier, until: launcherExited), prompt: prompt)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\" --socket \"$1\" </dev/zero >\"$2\" 2>/dev/null &", relay.path, host.scratch.endpoint.path, relay.scratch.path + "/out"]
        shell.terminationHandler = { _ in launcherExited.fire() }
        try shell.run()
        try await launcherExited.wait()
        try await relay.verdicts.wait { $0 == [.launcherExited] }
        #expect(prompt.requests.value.isEmpty)
        try await host.stop()
    }

    @Test func theRelayFailsWhenTheHostGoesAwayOrIsAbsent() async throws {
        let relay = try await SignedRelay()
        let host = try await Host(peers: relay.verifier)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path)
        try await host.events.wait { !$0.isEmpty }
        try await host.stop()
        #expect(try await run.exitCode() == 1)
        #expect(run.output.value.isEmpty)
        #expect(run.errors.value == "SeatRelay: the app closed the connection\n")

        let absent = try RelayRun(relay.path, host.scratch.endpoint.path)
        #expect(try await absent.exitCode() == 1)
        #expect(absent.output.value.isEmpty)
        #expect(absent.errors.value == "SeatRelay: nothing listens on the given socket\n")
    }

    @Test func theRelayRefusesADirectoryOthersCanEnter() async throws {
        let relay = try await SignedRelay()
        let host = try await Host(peers: relay.verifier)
        chmod(host.scratch.path + "/run", 0o755)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path)
        #expect(try await run.exitCode() == 1)
        #expect(run.errors.value == "SeatRelay: the socket directory is not private to this user\n")
        try await host.stop()
    }

    @Test func aReusedParentIdentifierIsNotTheLauncher() throws {
        // The parent exits while its signature is read, and another program gets its identifier.
        var parents: [pid_t] = [500, 1]
        #expect(throws: PeerRefusal.launcherExited) {
            _ = try SignedRelayVerifier.launcher(parent: { parents.removeFirst() }, describe: { _ in FakePeers.app })
        }
        #expect(throws: PeerRefusal.launcherUnidentified) {
            _ = try SignedRelayVerifier.launcher(parent: { 500 }, describe: { _ in nil })
        }
        #expect(try SignedRelayVerifier.launcher(parent: { 500 }, describe: { _ in FakePeers.app }) == FakePeers.app)
    }

    @Test func aReleaseBuildAcceptsOnlyTheRelayOfItsOwnTeam() {
        #expect(
            SignedRelayVerifier.relayRequirement(team: "ABCDE12345")
                == "identifier \"local.polypointer.relay\" and anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\""
        )
    }
}

/// A copy of the built relay with an ad hoc signature, and a verifier for exactly that signature.
private struct SignedRelay {
    let scratch: Scratch
    let path: String
    let verifier: RecordingVerifier
    var verdicts: Watched<[PeerRefusal]> { verifier.refusals }

    init(identifier: String = SignedRelayVerifier.relayIdentifier) async throws {
        scratch = try Scratch()
        path = scratch.path + "/SeatRelay"
        let products = Bundle(for: Scratch.self).bundleURL.deletingLastPathComponent()
        try FileManager.default.copyItem(at: products.appending(path: "SeatRelay"), to: URL(filePath: path))
        _ = try await Self.codesign("--force", "--sign", "-", "--identifier", identifier, path)
        let details = try await Self.codesign("-d", "-vvv", path)
        let hash = try #require(details.split(separator: "\n").first { $0.hasPrefix("CDHash=") }).dropFirst(7)
        verifier = RecordingVerifier(SignedRelayVerifier(
            relayRequirement: "identifier \"\(SignedRelayVerifier.relayIdentifier)\" and cdhash H\"\(hash)\""
        ))
    }

    private static func codesign(_ arguments: String...) async throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/codesign")
        process.arguments = arguments
        let output = Pipe()
        process.standardError = output
        let ended = Watched<Int32?>(nil)
        process.terminationHandler = { process in ended.update { $0 = process.terminationStatus } }
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        try #require(try await ended.wait { $0 != nil } == 0)
        return text
    }
}

private struct RecordingVerifier: PeerVerifying {
    let refusals = Watched<[PeerRefusal]>([])
    private let real: SignedRelayVerifier

    init(_ real: SignedRelayVerifier) { self.real = real }

    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp {
        do throws(PeerRefusal) {
            return try await real.launchingApp(of: peer)
        } catch {
            refusals.update { $0.append(error) }
            throw error
        }
    }
}

private struct DelayedVerifier: PeerVerifying {
    private let real: any PeerVerifying
    private let signal: Signal

    init(_ real: any PeerVerifying, until signal: Signal) {
        self.real = real
        self.signal = signal
    }

    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp {
        await signal.hold()
        return try await real.launchingApp(of: peer)
    }
}

private final class RelayRun: Sendable {
    let output = Watched("")
    let errors = Watched("")
    private let input = Pipe()
    /// Kept here because a pipe that is freed with the exited process never reports its end.
    private let outputPipe = Pipe(), errorPipe = Pipe()
    private let ended = Watched<(code: Int32?, open: Int)>((nil, 2))

    init(_ relay: String, _ socket: String) throws {
        let process = Process()
        process.executableURL = URL(filePath: relay)
        process.arguments = ["--socket", socket]
        process.standardInput = input
        process.terminationHandler = { [ended] process in ended.update { $0.code = process.terminationStatus } }
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        for (pipe, text) in [(outputPipe, output), (errorPipe, errors)] {
            pipe.fileHandleForReading.readabilityHandler = { [ended] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    ended.update { $0.open -= 1 }
                } else {
                    text.update { $0 += String(decoding: data, as: UTF8.self) }
                }
            }
        }
        try process.run()
    }

    func send(_ message: Value) throws {
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(message) + [0x0A])
    }

    func endInput() { try? input.fileHandleForWriting.close() }

    /// Returns once the relay exited and all its output was read.
    func exitCode() async throws -> Int32? { try await ended.wait { $0.code != nil && $0.open == 0 }.code }
}
