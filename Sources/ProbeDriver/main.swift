// ProbeDriver: one file per subcommand. Run it through scripts/gui-run, which launches the
// installed ProbeDriver.app so that its own permission grants apply.
// Exit codes: 0 ok, 1 measured failure, 64 usage, 70 not implemented or internal error,
// 75 not run (human input, runner gone), 77 missing permission grant.
import Foundation

let commands: [String: @MainActor ([String]) async -> Int32] = [
    "preflight": Preflight.run,
    "selftest": Selftest.run,
    "sentinel": SentinelCommand.run,
    "focus-gate": FocusGate.run,
    "other-app-gate": OtherAppGate.run,
    "hold-gate": HoldGate.run,
    "browser-gate": BrowserGate.run,
    "seize-gate": SeizeGate.run,
    "catalog": Catalog.run,
    "overlay": Overlay.run,
    "ax-same-app": AXSameApp.run,
    "guard": Guard.run,
    "capture": Capture.run,
    "browser-e2e": BrowserE2E.run,
    "events": Events.run,
    "second-mouse": SecondMouse.run,
    "accelerators": Accelerators.run,
    "agent-host": AgentHost.run,
]

let arguments = Array(CommandLine.arguments.dropFirst())
guard let name = arguments.first, let command = commands[name] else {
    Run.say("usage: ProbeDriver <\(commands.keys.sorted().joined(separator: "|"))> [options]")
    Run.finish(ExitCode.usage)
}
if !arguments.contains("--hold"), let ms = ProcessInfo.processInfo.environment["POLY_HANG_BEFORE_PID_MS"].flatMap({ UInt32($0) }) {
    usleep(ms * 1000)
}
Run.start()
Task { @MainActor in
    Run.finish(await command(Array(arguments.dropFirst())))
}
CFRunLoopRun()
