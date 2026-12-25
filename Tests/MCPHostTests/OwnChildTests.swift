import Darwin
import Foundation
import SystemKit
import Testing
@testable import MCPHost

struct OwnChildTests {
    /// What a shell writes that is started as if it were this program. Nil when it was refused.
    private func output(isExpected: (PeerToken) -> Bool) throws -> (refusal: OwnChild.Refusal?, text: String) {
        let input = Pipe(), output = Pipe()
        var refusal: OwnChild.Refusal?
        do throws(OwnChild.Refusal) {
            _ = try OwnChild.start(
                "/bin/sh", ["-c", "echo ran; /usr/bin/env"], input: input.fileHandleForReading.fileDescriptor,
                output: output.fileHandleForWriting.fileDescriptor, isExpected: isExpected)
        } catch { refusal = error }
        try output.fileHandleForWriting.close()
        return (refusal, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    @Test func expectedChildRunsWithTheFixedEnvironment() throws {
        // The shell sets the last four itself.
        let ours = Set(ProcessInfo.processInfo.environment.keys)
            .subtracting(ChildProcess.environment.keys).subtracting(["PWD", "SHLVL", "_", "OLDPWD"])
        let (refusal, text) = try output { _ in true }
        #expect(refusal == nil)
        #expect(text.hasPrefix("ran\n") && text.contains("PATH=/usr/bin:/bin"))
        #expect(!ours.isEmpty && ours.allSatisfy { !text.contains("\n\($0)=") })
    }

    /// The real comparison: a shell is not this program, and none of its code runs.
    @Test func otherProgramNeverRuns() throws {
        let (refusal, text) = try output(isExpected: OwnParent.isOwnProgram)
        #expect(refusal == .otherProgram)
        #expect(text.isEmpty)
    }

    @Test func endOfTheChildIsReportedOnce() async throws {
        let input = Pipe(), output = Pipe()
        let ends = AsyncStream<Void>.makeStream()
        let child = try OwnChild.start(
            "/bin/cat", [], input: input.fileHandleForReading.fileDescriptor,
            output: output.fileHandleForWriting.fileDescriptor, isExpected: { _ in true }, onExit: { ends.continuation.yield() })
        child.forceEnd()
        var iterator = ends.stream.makeAsyncIterator()
        await iterator.next()
        child.forceEnd()
        #expect(ProcessSignal.isRunning(child.pid) == false, "it was reaped")
    }
}
