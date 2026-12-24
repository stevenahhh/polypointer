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
        let parent = PeerToken(words: Array(1...8)), successor = PeerToken(words: Array(2...9))
        var parents = [parent, successor]
        #expect(throws: PeerRefusal.launcherExited) {
            _ = try SignedRelayVerifier.launcher(parent: { parents.removeFirst() }, describe: { _ in FakePeers.app })
        }
        // The same process with a new version is the same process after an `exec`.
        var images = [parent, PeerToken(words: Array(1...7) + [99])]
        #expect(throws: PeerRefusal.launcherChanged) {
            _ = try SignedRelayVerifier.launcher(parent: { images.removeFirst() }, describe: { _ in FakePeers.app })
        }
        // The parent exits before its token is read, which is then that of another process.
        var identifiers: [pid_t] = [500, 1]
        #expect(throws: PeerRefusal.launcherExited) {
            _ = try SignedRelayVerifier.parent(identifier: { identifiers.removeFirst() }, token: { _ in successor })
        }
        #expect(try SignedRelayVerifier.parent(identifier: { 500 }, token: { _ in parent }) == parent)
        #expect(throws: PeerRefusal.launcherUnidentified) {
            _ = try SignedRelayVerifier.launcher(parent: { parent }, describe: { _ in nil })
        }
        #expect(try SignedRelayVerifier.launcher(parent: { parent }, describe: { _ in FakePeers.app }) == FakePeers.app)
    }

    @Test func aLauncherThatBecomesAnotherProgramIsToldSo() async throws {
        let relay = try await SignedRelay()
        let gate = Signal()
        let prompt = FakePrompt(gate: gate)
        let host = try await Host(peers: relay.verifier, prompt: prompt)
        let script = "\"$0\" --socket \"$1\" </dev/zero & read line; exec /bin/cat"
        let run = try RelayRun(["/bin/zsh", "-f", "-c", script, relay.path, host.scratch.endpoint.path])
        try await prompt.requests.wait { !$0.isEmpty }
        try run.send(["go": "on"])
        try run.send(["now": "cat"])
        try await run.output.wait { $0.contains("cat") }
        gate.fire()
        try await run.output.wait { $0.contains("has become another program") }
        run.endInput()
        #expect(try await run.exitCode() == 0)
        try await host.stop()
    }

    /// The file of a running program can be replaced, by an approved one for example. The program
    /// then no longer matches its file, and its hash proves nothing.
    @Test func aLauncherWhoseFileWasReplacedHasNoIdentity() async throws {
        let relay = try await SignedRelay()
        let gate = Signal(), prompt = FakePrompt()
        let verifier = DelayedVerifier(relay.verifier, until: gate)
        let host = try await Host(peers: verifier, prompt: prompt)
        let launcher = relay.scratch.path + "/launcher"
        try launcherSource.write(toFile: launcher + ".c", atomically: true, encoding: .utf8)
        try await output(of: "/usr/bin/cc", "-o", launcher, launcher + ".c")
        let run = try RelayRun([launcher, relay.path, "--socket", host.scratch.endpoint.path])
        try await verifier.entered.wait()
        try FileManager.default.copyItem(atPath: "/bin/zsh", toPath: launcher + ".new")
        try #require(rename(launcher + ".new", launcher) == 0)
        gate.fire()
        #expect(try await run.exitCode() == 1)
        #expect(relay.verdicts.value == [.launcherUnidentified])
        #expect(prompt.requests.value.isEmpty)
        try await host.stop()
    }

    /// The signature is the right one in every case. In the last ones an entitlement opens the runtime again.
    @Test(arguments: [
        nil, "com.apple.security.cs.disable-library-validation", "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.get-task-allow",
    ])
    func aRelayThatOtherProgramsCanLoadCodeIntoIsRefused(_ entitlement: String?) async throws {
        let relay = try await SignedRelay(isHardened: entitlement != nil, entitlement: entitlement)
        let prompt = FakePrompt()
        let host = try await Host(peers: relay.verifier, prompt: prompt)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path)
        #expect(try await run.exitCode() == 1)
        #expect(run.output.value.contains("Install Polypointer again"))
        #expect(relay.verdicts.value == [.relayNotHardened])
        #expect(prompt.requests.value.isEmpty)
        try await host.stop()
    }

    /// Running programs stand in for the app, since a test runs in a program that it cannot sign.
    @Test func anAppThatIsNotHardenedOrHasNoTeamLetsNobodyConnect() async throws {
        for (isHardened, entitlement, refusal) in [
            (false, nil, .notHardened), (true, "com.apple.security.get-task-allow", .notHardened), (true, nil, .notSigned),
        ] as [(Bool, String?, HostRefusal)] {
            let program = try await SignedRelay(isHardened: isHardened, entitlement: entitlement)
            let scratch = try Scratch()
            let accepted = Watched<[Int32]>([])
            let listener = try ListeningSocket(scratch.endpoint) { descriptor in accepted.update { $0.append(descriptor) } }
            let run = try RelayRun(program.path, scratch.endpoint.path)
            let descriptor = try #require(try await accepted.wait { !$0.isEmpty }.first)
            let code = try #require(PeerToken(socket: descriptor).flatMap(SignedRelayVerifier.process))
            #expect(throws: refusal) { _ = try SignedRelayVerifier(host: code) }
            close(descriptor)
            _ = try await run.exitCode()
            listener.close()
        }
    }

    @Test func anAdHocRelayDoesNotPassForTheRelayOfATeam() async throws {
        let relay = try await SignedRelay()
        let requirement = try #require(LaunchIdentity.team(identifier: SignedRelayVerifier.relayIdentifier, team: "ABCDE12345").requirement)
        let verifier = RecordingVerifier(SignedRelayVerifier(relayRequirement: requirement))
        let host = try await Host(peers: verifier)
        #expect(try await RelayRun(relay.path, host.scratch.endpoint.path).exitCode() == 1)
        #expect(verifier.refusals.value == [.notTheRelay])
        try await host.stop()
    }

    /// Both copies of the launcher are signed ad hoc. One claims to be zsh, in words that codesign
    /// accepts and that the program does not meet.
    @Test func anApprovalIsNotSharedWithAProgramThatOnlyClaimsTheSameSignature() async throws {
        let relay = try await SignedRelay()
        let prompt = FakePrompt()
        let host = try await Host(peers: relay.verifier, prompt: prompt)
        let socket = host.scratch.endpoint.path, shell = ["/bin/zsh", "-f", "-c", "\"$0\" --socket \"$1\"; exit $?", relay.path, socket]
        let launcher = relay.scratch.path + "/launcher", forged = launcher + "-forged"
        try launcherSource.write(toFile: launcher + ".c", atomically: true, encoding: .utf8)
        try await output(of: "/usr/bin/cc", "-o", launcher, launcher + ".c")
        try FileManager.default.copyItem(atPath: launcher, toPath: forged)
        try await output(of: "/usr/bin/codesign", "-f", "-s", "-", "--identifier", "com.example.launcher", launcher)
        try await output(
            of: "/usr/bin/codesign", "-f", "-s", "-", "--identifier", "com.apple.zsh",
            "-r=designated => identifier \"com.apple.zsh\" and anchor apple", forged
        )

        var runs: [RelayRun] = []
        for (command, prompts) in [(shell, 1), (shell, 1), ([forged, relay.path, "--socket", socket], 2), ([launcher, relay.path, "--socket", socket], 3)] {
            runs.append(try RelayRun(command))
            let seats = runs.count
            try await host.events.wait { $0.count { if case .opened = $0 { true } else { false } } == seats }
            #expect(prompt.requests.value.count == prompts)
        }
        let identities = prompt.requests.value.map(\.app.identity)
        #expect(identities.first == .apple(identifier: "com.apple.zsh"))
        #expect(identities.dropFirst().allSatisfy { if case .program = $0 { true } else { false } })
        for run in runs { run.endInput() }
        for run in runs { #expect(try await run.exitCode() == 0) }
        try await host.stop()
    }

    @Test func aNameThatReadsAsRequirementLanguageProvesNothing() {
        let hostile = "x\" or always or identifier \"x"
        #expect(LaunchIdentity.apple(identifier: hostile).requirement == nil)
        #expect(LaunchIdentity.team(identifier: hostile, team: "ABCDE12345").requirement == nil)
        #expect(LaunchIdentity.team(identifier: "x", team: hostile).requirement == nil)
        #expect(LaunchIdentity.program(hash: "").requirement == nil)
    }

    @Test func theRelayFailsWithoutASignalWhenItsClientStoppedReading() async throws {
        let relay = try await SignedRelay()
        let gate = Signal()
        let host = try await Host(peers: relay.verifier, prompt: FakePrompt(.denied, gate: gate))
        let script = "{ \"$0\" --socket \"$1\"; echo \"exit $?\" >&2; } | { exec <&-; echo closed >&2; }"
        let run = try RelayRun(["/bin/zsh", "-f", "-c", script, relay.path, host.scratch.endpoint.path])
        try await run.errors.wait { $0.contains("closed") }
        gate.fire()
        _ = try await run.exitCode()
        #expect(run.errors.value.hasSuffix("exit 1\n"))
        try await host.stop()
    }

    @Test func theRelayFailsWithoutASignalWhenTheHostClosesWhileItWrites() async throws {
        let relay = try await SignedRelay()
        let scratch = try Scratch()
        let listener = try ListeningSocket(scratch.endpoint) { close($0) }
        for _ in 0..<20 {
            let run = try RelayRun(["/bin/zsh", "-f", "-c", "\"$0\" --socket \"$1\" </dev/zero; exit $?", relay.path, scratch.endpoint.path])
            #expect(try await run.exitCode() == 1)
        }
        listener.close()
    }
}

/// Runs its arguments as a child and stays the parent until the child ends.
private let launcherSource = """
    #include <sys/wait.h>
    #include <unistd.h>
    int main(int count, char **arguments) {
        int status = 0;
        if (fork() == 0) { execv(arguments[1], arguments + 1); _exit(9); }
        wait(&status);
        return WEXITSTATUS(status);
    }
    """

/// The standard error of a tool that must succeed.
@discardableResult
private func output(of tool: String, _ arguments: String...) async throws -> String {
    try await output(of: tool, arguments)
}

@discardableResult
private func output(of tool: String, _ arguments: [String]) async throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: tool)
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

/// A copy of the built relay with an ad hoc signature, and a verifier for exactly that signature.
struct SignedRelay {
    let scratch: Scratch
    let path: String
    let verifier: RecordingVerifier
    var verdicts: Watched<[PeerRefusal]> { verifier.refusals }

    init(identifier: String = SignedRelayVerifier.relayIdentifier, isHardened: Bool = true, entitlement: String? = nil) async throws {
        scratch = try Scratch()
        path = scratch.path + "/SeatRelay"
        let products = Bundle(for: Scratch.self).bundleURL.deletingLastPathComponent()
        try FileManager.default.copyItem(at: products.appending(path: "SeatRelay"), to: URL(filePath: path))
        var options = isHardened ? ["--options", "runtime"] : []
        if let entitlement {
            let file = path + ".plist"
            try PropertyListSerialization.data(fromPropertyList: [entitlement: true], format: .xml, options: 0).write(to: URL(filePath: file))
            options += ["--entitlements", file]
        }
        try await output(of: "/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier] + options + [path])
        let details = try await output(of: "/usr/bin/codesign", "-d", "-vvv", path)
        let hash = try #require(details.split(separator: "\n").first { $0.hasPrefix("CDHash=") }).dropFirst(7)
        verifier = RecordingVerifier(SignedRelayVerifier(
            relayRequirement: "identifier \"\(SignedRelayVerifier.relayIdentifier)\" and cdhash H\"\(hash)\""
        ))
    }
}

struct RecordingVerifier: PeerVerifying {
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
    let entered = Signal()
    private let real: any PeerVerifying
    private let signal: Signal

    init(_ real: any PeerVerifying, until signal: Signal) {
        self.real = real
        self.signal = signal
    }

    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp {
        entered.fire()
        await signal.hold()
        return try await real.launchingApp(of: peer)
    }
}

final class RelayRun: Sendable {
    let output = Watched("")
    let errors = Watched("")
    private let input = Pipe()
    /// Kept here because a pipe that is freed with the exited process never reports its end.
    private let outputPipe = Pipe(), errorPipe = Pipe()
    private let ended = Watched<(code: Int32?, open: Int)>((nil, 2))

    convenience init(_ relay: String, _ socket: String, reading: Bool = true) throws {
        try self.init([relay, "--socket", socket], reading: reading)
    }

    init(_ command: [String], reading: Bool = true) throws {
        let process = Process()
        process.executableURL = URL(filePath: command[0])
        process.arguments = Array(command.dropFirst())
        process.standardInput = input
        process.terminationHandler = { [ended] process in ended.update { $0.code = process.terminationStatus } }
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        if reading { startReading() }
    }

    func startReading() {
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
    }

    func send(_ message: Value) throws {
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(message) + [0x0A])
    }

    func endInput() { try? input.fileHandleForWriting.close() }

    /// Returns once the relay exited and all its output was read.
    func exitCode() async throws -> Int32? { try await ended.wait { $0.code != nil && $0.open == 0 }.code }
}
