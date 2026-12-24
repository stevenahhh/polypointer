import Foundation
import Testing
@testable import MCPHost

struct ChildProcessTests {
    private func output(_ program: ChildProgram, _ arguments: [String]) throws -> String {
        let process = try ChildProcess.make(program, arguments), pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// A real child, while this process has more variables than a child may see. The test sets none of its own, because
    /// other tests start programs at the same time, and these read the environment without a lock.
    @Test func childSeesOnlyTheFixedEnvironment() throws {
        #expect(!Set(ProcessInfo.processInfo.environment.keys).isSubset(of: ChildProcess.environment.keys))
        let lines = try output(.shell, ["-c", "/usr/bin/env"]).split(separator: "\n").map(String.init)
        var seen = Dictionary(lines.compactMap { line in
            line.firstIndex(of: "=").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
        }) { $1 }
        for own in ["PWD", "SHLVL", "_", "OLDPWD"] { seen[own] = nil }  // set by the shell itself
        #expect(seen == ChildProcess.environment)
        #expect(ChildProcess.environment.keys.sorted() == ["HOME", "LANG", "PATH", "TMPDIR", "USER"])
    }

    @Test func everyProgramHasAnAbsolutePath() throws {
        let check = try SelfCheck(holdsGrant: false, executable: URL(filePath: "/tmp/ProbeDriver"))
        for program in [ChildProgram.shell, .open, .unchecked("/bin/echo", check)] {
            #expect(try ChildProcess.make(program, []).executableURL?.path.hasPrefix("/") == true)
        }
        #expect(throws: ChildProcess.NoExecutable.self) { _ = try ChildProcess.make(.unchecked("echo", check), []) }
    }

    @Test func programOfTheCallerNeedsAProcessWithoutGrants() {
        let build = URL(filePath: "/tmp/build/ProbeDriver")
        #expect(throws: SelfCheck.Refusal.holdsGrant) { _ = try SelfCheck(holdsGrant: true, executable: build) }
        #expect(throws: SelfCheck.Refusal.inAppBundle) {
            _ = try SelfCheck(holdsGrant: false, executable: URL(filePath: "/tmp/ProbeDriver.app/Contents/MacOS/ProbeDriver"))
        }
        #expect(throws: SelfCheck.Refusal.inAppBundle) { _ = try SelfCheck(holdsGrant: false, executable: nil) }
        #expect(throws: Never.self) { _ = try SelfCheck(holdsGrant: false, executable: build) }
    }

    @Test func appIsOpenedOnlyWithTheExpectedSignature() {
        let finder = URL(filePath: "/System/Library/CoreServices/Finder.app")
        #expect(AppSignature.matches(finder, .apple(identifier: "com.apple.finder")))
        #expect(!AppSignature.matches(finder, .apple(identifier: "com.apple.Safari")))
        #expect(!AppSignature.matches(finder, .team(identifier: "com.apple.finder", team: "ABCDE12345")))
        #expect(!AppSignature.matches(URL(filePath: "/nonexistent.app"), .apple(identifier: "com.apple.finder")))
    }
}
