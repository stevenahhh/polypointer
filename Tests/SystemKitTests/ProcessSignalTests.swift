import Darwin
import Foundation
import Synchronization
import Testing
@testable import SystemKit

/// Processes that exist only here. It writes down what would be sent, and nothing is ever sent.
private final class InventedProcesses: Sendable {
    static let own: Int32 = 500
    private let state = Mutex<(facts: [Int32: ProcessFacts], sent: [[Int32]])>(([:], []))

    var sent: [[Int32]] { state.withLock { $0.sent } }

    func run(_ pid: Int32, parent: Int32 = 1, start: UInt64 = 10, executable: String? = "/x/probe") {
        let facts = ProcessFacts(parent: parent, start: ProcessStart(seconds: start, microseconds: 0), executable: executable)
        state.withLock { $0.facts[pid] = facts }
    }

    func end(_ pid: Int32) { state.withLock { $0.facts[pid] = nil } }

    var calls: ProcessCalls {
        ProcessCalls(
            ownIdentifier: Self.own, facts: { [self] pid in state.withLock { $0.facts[pid] } },
            send: { [self] pid, signal in
                state.withLock { $0.sent.append([pid, signal]) }
                return 0
            })
    }
}

/// On 2026-12-25 a signal to -1 ended every program of the person.
@Suite struct ProcessSignalTests {
    private let processes = InventedProcesses()

    /// Even if the system told something about them, and even if they looked like the expected process.
    @Test(arguments: [Int32.min, -500, -1, 0, 1, InventedProcesses.own]) func whatNamesNoOtherSingleProcessGetsNoSignal(pid: Int32) {
        processes.run(pid, parent: InventedProcesses.own)
        #expect(KnownProcess(pid, running: "/x/probe", processes.calls) == nil)
        #expect(!ProcessSignal.send(SIGTERM, to: .ownChild(pid), processes.calls))
        #expect(processes.sent == [])
    }

    /// A number from the system or from a file says nothing about who has it.
    @Test(arguments: ["/", "", "//", "/x", "/x/", "x/probe", "probe", "/x/other"]) func onlyTheFullPathOfTheProgramNamesAProcess(path: String) throws {
        processes.run(7)
        if let wrong = KnownProcess(7, running: path, processes.calls) { _ = ProcessSignal.send(SIGKILL, to: .known(wrong), processes.calls) }
        #expect(processes.sent == [])
        let known = try #require(KnownProcess(7, running: "/x/probe", processes.calls))
        #expect(ProcessSignal.send(SIGKILL, to: .known(known), processes.calls))
    }

    @Test func aQuestionAboutAllProcessesHasNoAnswer() {
        for pid in [Int32.min, -1, 0, 1] {
            processes.run(pid)
            #expect(ProcessSignal.isRunning(pid, processes.calls) == nil)
        }
        processes.run(7, executable: nil)
        #expect(ProcessSignal.isRunning(7, processes.calls) == true, "it ended and was not reaped")
        #expect(ProcessSignal.isRunning(8, processes.calls) == false)
        #expect(processes.sent == [], "a question sends nothing")
    }

    @Test func onlyAnOwnChildIsSignalledAsOne() {
        processes.run(7, parent: InventedProcesses.own)
        processes.run(8, parent: 1)
        #expect(ProcessSignal.send(SIGKILL, to: .ownChild(7), processes.calls))
        #expect(!ProcessSignal.send(SIGKILL, to: .ownChild(8), processes.calls))
        #expect(!ProcessSignal.send(SIGKILL, to: .ownChild(9), processes.calls))
        #expect(processes.sent == [[7, SIGKILL]])
    }

    @Test func anIdentifierThatWasGivenOutAgainGetsNoSignal() throws {
        processes.run(7)
        let known = try #require(KnownProcess(7, running: "/x/probe", processes.calls))
        #expect(ProcessSignal.send(SIGTERM, to: .known(known), processes.calls))
        processes.run(7, start: 11)
        #expect(!ProcessSignal.send(SIGTERM, to: .known(known), processes.calls), "started later")
        processes.run(7, executable: "/Applications/Other.app/Other")
        #expect(!ProcessSignal.send(SIGTERM, to: .known(known), processes.calls), "another program")
        processes.run(7, executable: nil)
        #expect(!ProcessSignal.send(SIGTERM, to: .known(known), processes.calls), "it has ended")
        processes.end(7)
        #expect(!ProcessSignal.send(SIGTERM, to: .known(known), processes.calls))
        #expect(processes.sent == [[7, SIGTERM]])
    }

    /// Reads only. The tests run in a process of their own, whose parent is alive.
    @Test func theSystemTellsWhoAProcessIs() throws {
        let facts = try #require(ProcessCalls.live.facts(getpid()))
        #expect(facts.parent == getppid() && facts.start == ProcessStart(of: getpid()) && facts.executable != nil)
        let own = try #require(facts.executable)
        #expect(KnownProcess(getpid(), running: own) == nil && KnownProcess(-1, running: own) == nil && KnownProcess(getppid(), running: "/") == nil)
        #expect(ProcessSignal.isRunning(getppid()) == true && ProcessSignal.isRunning(Int32.max) == false)
    }
}

/// Finds every place that could end another program, by its text. A name that is put together at run time hides from it.
private enum SignalScan {
    /// A call that spans two lines is found as well.
    private static var patterns: [Regex<Substring>] {
        [
            #/\b(?:kill|killpg|sigqueue|pthread_kill)\s*\(\s*[^)\s]/#, #/\b(?:Darwin|os|signal)\s*\.\s*(?:kill|killpg|pidfd_send_signal)\b/#,
            #/\b(?:pkill|killall|killpg|forceTerminate|task_terminate|osascript|NSAppleScript|launchctl)\b/#, #/\btell\s+app/#,
            #/\.\s*(?:kill|terminate|send_signal)\s*\(/#, #/\bkill\s+(?:-|\$|["']|\d|[A-Z]{3})/#, #/\bxargs\b[^\n]*\bkill/#,
            #/["']kill["']\s*[,)\]]|\/kill["']/#, #/\bimport\b[^\n]*\bkill\b/#, #/=\s*kill\b(?!\s*\()/#, #/\bsyscall\s*\(/#,
            #/\bprocess_signal\s*\.\s*_[a-z]/#,
            // A folder, an empty or a relative path in place of the program.
            #/\bknown\s*\([^)\n]*,\s*["'](?:[^"'\/\n][^"'\n]*|[^"'\n]*\/)?["']/#,
        ]
    }

    /// The function of each language.
    static let functions: Set = ["Sources/SystemKit/ProcessSignal.swift", "scripts/process_signal.py"]

    /// Each line that may stay, word for word. A new or changed one fails the test until somebody has looked at it.
    static let allowed = [
        // The app ends itself.
        "Sources/PolypointerApp/AppDelegate.swift": [
            "var terminate: @MainActor () -> Void = { NSApp.terminate(nil) }", "MainActor.assumeIsolated { self?.terminate() }", "appKit.terminate()",
        ],
        "Sources/ProbeTarget/ProbeApp.swift": ["channel?.onClose = { NSApp.terminate(nil) }", "NSApp.terminate(nil)"],
        // The tests signal themselves, because a dispatch source hears nothing else.
        "Tests/PolypointerAppTests/QuitTests.swift": [
            "MainActor.assumeIsolated { app.appKit.terminate() }", "case .terminated: kill(getpid(), SIGTERM)",
            "case .interrupted: kill(getpid(), SIGINT)", "case .hungUp: kill(getpid(), SIGHUP)",
            "#expect(Self.stopsWhileTheMainThreadIsHeld(app.host) { kill(getpid(), SIGTERM) })", "kill(getpid(), SIGUSR1)",
        ],
        // The object of an own child, which sends nothing once the child was waited for.
        "Sources/ProbeDriver/Guard.swift": ["DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if show.isRunning { show.terminate() } }"],
        "scripts/e2e": ["self.process.kill()"],
        // The same, and methods named kill that go through the function.
        "scripts/agent-test": [
            "self.kill()", "def kill(self):", "self.process.kill()", "self.kill()", "self.kill()", "def kill(self):", "self.launcher.terminate()",
            "host.at_end.append(lambda: [agent.process.terminate() for agent in agents])",
        ],
        "scripts/agent-test-cases.py": ["one.kill()", "parent.kill()"],
        "scripts/gui-run": ["app.kill()", "self.launcher.send_signal(sig)", "def kill(self):", "self.guardian.terminate()", "guardian.terminate()"],
        // A recorder in place of the call, and an own child.
        "scripts/gui-run-cases.py": [
            "def kill(pid, sig):", "p._kill, p._look, g.wait_exit = kill, running.get, (lambda pid, limit: pid not in running)", "child.kill()",
        ],
    ]

    /// The lines, from the first to the last.
    static func finds(in text: String) -> [String] {
        // Otherwise "app.forceTerminate" is one word.
        let starts = Set(patterns.flatMap { text.matches(of: $0.wordBoundaryKind(.simple)) }.map { match in
            text[..<match.range.lowerBound].lastIndex(of: "\n").map(text.index(after:)) ?? text.startIndex
        })
        return starts.sorted().map { text[$0...].prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces) }
    }
}

@Suite struct SignalScanTests {
    /// Lines as they stood here on the day of the incident, and other ways to end a program.
    @Test(arguments: [
        "kill(pid, SIGTERM)", "kill(holder.app.processIdentifier, SIGKILL)", "Darwin.kill(pid, SIGCONT)", "return kill(pid, 0) != 0",
        "let send = Darwin.kill", "let end = kill", "kill(\n    pid, 9)", "os.kill(pid, sig)", "os.killpg(group, sig)", "send = os.kill",
        "killpg(group, 9)", "/usr/bin/killall Finder", "pkill -x Polypointer", "kill -9 $pid", "kill $pid", "kill TERM \"$pid\"", "kill 4711",
        "[\"/bin/kill\", str(pid)]", "[\"kill\", \"-9\", \"1\"]", "kill(getpid(), 0); kill(-1, 15)", "self.process.kill()",
        "NSRunningApplication(processIdentifier: pid)?.terminate()", "app.forceTerminate()", "let end = app.forceTerminate",
        "NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { $0.terminate() }", "app\n    .terminate()",
        "osascript -e 'tell application \"Finder\" to quit'", "[\"/usr/bin/osascript\", \"-e\", text]", "NSAppleScript(source: text)",
        "tell app \"Finder\" to quit", "launchctl kill TERM gui/501/x", "[\"launchctl\", \"bootout\", name]", "pgrep Finder | xargs kill",
        "pgrep Finder | xargs -n1 /bin/kill -9", "known(pid, \"/\")", "known(pid, \"\")", "known(pid, \"/bin/\")", "known(pid, 'sleep')",
        "from os import kill as end", "getattr(os, \"kill\")", "dlsym(handle, \"kill\")", "syscall(37, pid, 9)", "task_terminate(task)",
        "process_signal._kill(pid, 9)",
    ])
    func everySpellingIsFound(_ line: String) { #expect(!SignalScan.finds(in: line).isEmpty) }

    @Test(arguments: [
        "a release after the kill", "the kills (100)", "skill(x)", "the app terminates (soon)", "known(pid, \"/bin/sleep\")", "known(pid, *PROGRAMS)",
        "process_signal.send(sig, process)",
    ])
    func whatEndsNothingIsNot(_ line: String) { #expect(SignalScan.finds(in: line).isEmpty) }

    @Test func nothingElseSendsASignal() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var seen: Set<String> = [], found: [String: [String]] = [:]
        for folder in ["Sources", "Tests", "scripts"] {
            let base = root.appending(path: folder)
            for case let name as String in try #require(FileManager.default.enumerator(atPath: base.path)) {
                let path = "\(folder)/\(name)", file = base.appending(path: name)
                guard path != "Tests/SystemKitTests/ProcessSignalTests.swift", !name.contains("__pycache__"),
                      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      let text = String(data: try Data(contentsOf: file), encoding: .utf8)
                else { continue }
                seen.insert(path)
                let finds = SignalScan.finds(in: text)
                if !finds.isEmpty, !SignalScan.functions.contains(path) { found[path] = finds }
            }
        }
        #expect(SignalScan.functions.isSubset(of: seen) && seen.contains("scripts/gui-run") && seen.contains("Tests/GuardKitTests/WatchdogTests.swift"))
        #expect(found == SignalScan.allowed)
    }
}
