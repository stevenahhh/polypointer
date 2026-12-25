import AppKit
import ApplicationServices
@_spi(ContentCase) import AXDriver
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit

/// `ax-live --windows`: nothing is pressed or typed. How soon after ProbeTarget started accessibility shows its windows, by the raw
/// calls of the harness and by `AccessibilityDriver.observe`, every 100 ms for 5 s. It tells a harness that asked too early from a
/// driver that cannot find or keep a window. What each series means is fixed in `finding`, on 2026-12-25, before any run.
enum AXLiveWindows {
    static let interval = 0.1, duration = 5.0
    /// The first look counts as at once up to here, and the driver may be this much behind accessibility.
    static let immediateMs = 150.0, slackMs = 300.0

    /// What the raw calls of the harness showed of ProbeTarget at one moment.
    struct Raw: Sendable {
        var windowsError: Int32 = 0
        var titles: [String] = []
        var mainError: Int32 = 0
        var main: String?
        var childrenError: Int32 = 0
        /// The title of the first button directly in window B.
        var button: String?

        var isReady: Bool { titles.contains("A") && titles.contains("B") && button != nil }
        /// Of window B, its button and its field, by name.
        var answers: [String: Answers] = [:]
    }

    /// What AppKit answers for each attribute of an element, by the single call and by the multiple one that the driver uses, and what
    /// the rule of the driver makes of it. No value is ever in it, only whether there was one.
    struct Answers {
        static let names = ContentCase.attributeNames

        var rows: [String] = []
        /// The attributes that the multiple call answered with an error that is not absence: the driver counts them as unread.
        var unread: [String] = []

        init(_ element: AXUIElement) {
            AXUIElementSetMessagingTimeout(element, 0.5)
            var copied: CFArray?
            let call = AXUIElementCopyMultipleAttributeValues(element, Self.names as CFArray, [], &copied)
            let multiple = copied as? [AnyObject] ?? []
            for (index, name) in Self.names.enumerated() {
                var value: CFTypeRef?
                let single = Self.kind(AXUIElementCopyAttributeValue(element, name as CFString, &value), value)
                let together = index < multiple.count ? Self.kind(.success, multiple[index]) : "call \(call.rawValue)"
                var isAbsence = true
                if together.hasPrefix("error "), let code = Int32(together.dropFirst(6)) {
                    isAbsence = AccessibilityDriver.isAbsence(code: code)
                    if !isAbsence { unread.append(name) }
                }
                rows.append("\(name) single=\(single) multiple=\(together)\(isAbsence ? "" : " UNREAD")")
            }
        }

        /// "value", "null" or "error N".
        static func kind(_ error: AXError, _ value: AnyObject?) -> String {
            if error != .success { return "error \(error.rawValue)" }
            guard let value else { return "null" }
            if value is NSNull { return "null" }
            var failure = AXError.success
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError,
               AXValueGetValue(value as! AXValue, .axError, &failure) {
                return "error \(failure.rawValue)"
            }
            return "value"
        }
    }

    struct Sample {
        /// Since ProbeTarget reported that it was ready.
        var ms: Double
        var isRawReady: Bool
        var isDriverReady: Bool
        var detail: [String: Any]
    }

    enum Finding: String {
        /// Both read the windows at the first look.
        case immediate
        /// Both read them only after a while: the harness asked too early, and the driver is not the cause.
        case targetLate
        /// Accessibility shows the windows and the driver does not: the product.
        case driverLate
        /// Accessibility did not show them within the time: the harness, a grant or the process, not the product.
        case neverRead

        var isFine: Bool { self == .immediate || self == .targetLate }
    }

    static func finding(_ samples: [Sample]) -> (finding: Finding, rawMs: Double?, driverMs: Double?) {
        let raw = samples.first(where: \.isRawReady)?.ms, driver = samples.first(where: \.isDriverReady)?.ms
        guard let raw else { return (.neverRead, nil, driver) }
        guard let driver, driver <= raw + slackMs else { return (.driverLate, raw, driver) }
        return (raw <= immediateMs ? .immediate : .targetLate, raw, driver)
    }

    @MainActor
    static func run() async -> Int32 {
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        guard let log = GateLog(gate: "ax-live", settings: ["case": "windows"], planned: 1) else { return ExitCode.failure }
        let clock = SystemEngineClock(), services = SystemServices(clock: clock)
        services.start()
        let driver = AccessibilityDriver(services: services, clock: clock)
        let session: TargetSession
        switch await FocusRig.launch(log) {
        case .over(let code): return code
        case .launched(_, let launched): session = launched
        }
        let began = ProcessInfo.processInfo.systemUptime
        do {
            let layout = try await FocusRig.answer(["cmd": "layout"], session)
            guard let number = ((layout.fields["windows"] as? [String: [String: Any]])?["B"])?["number"] as? Int else {
                throw FocusMissing("layout: the number of B is missing")
            }
            let window = WindowRef(pid: session.pid, windowID: UInt32(number)), pid = session.pid
            let trial = log.start(sub: "windows", preconditions: [:])
            var samples: [Sample] = []
            for step in 0...Int(duration / interval) {
                let wait = began + Double(step) * interval - ProcessInfo.processInfo.systemUptime
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                samples.append(await sample(pid, driver, window, since: began))
            }
            let (found, rawMs, driverMs) = finding(samples)
            var metrics: [String: Double] = ["samples": Double(samples.count)]
            if let rawMs { metrics["rawReadyAtMs"] = rawMs.rounded() }
            if let driverMs { metrics["driverReadyAtMs"] = driverMs.rounded() }
            if !found.isFine { trial.fail(metrics) }
            // The windows as ProbeTarget shows them at the start, and with the controls that an ordinary window has besides.
            var elements: [String: Any] = ["start": await AXLiveElements.dump(pid)]
            for extra in ["controls", "checkBox", "toolbar"] { _ = try await FocusRig.answer(["cmd": extra, "win": "B", "on": true], session) }
            _ = await OverlayStage.wait(2) { await AXLiveElements.roles(pid).contains("AXPopUpButton") }
            elements["withControls"] = await AXLiveElements.dump(pid)
            _ = trial.end(
                pass: found.isFine, metrics: metrics, detail: ["finding": found.rawValue, "series": samples.map(\.detail), "elements": elements])
            log.finish(detail: ["finding": found.rawValue])
            Run.say("ax-live windows: \(found.rawValue); accessibility ready at \(rawMs.map { "\(Int($0.rounded())) ms" } ?? "never"), "
                + "the driver at \(driverMs.map { "\(Int($0.rounded())) ms" } ?? "never")")
            return found.isFine ? ExitCode.ok : ExitCode.failure
        } catch {
            return FocusRig.stop(error, log)
        }
    }

    @MainActor
    private static func sample(_ pid: pid_t, _ driver: AccessibilityDriver, _ window: WindowRef, since began: Double) async -> Sample {
        let at = ProcessInfo.processInfo.systemUptime
        let raw = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async { continuation.resume(returning: look(pid)) }
        }
        let rawMs = (ProcessInfo.processInfo.systemUptime - at) * 1000
        var driverReady = false, seen = ""
        do {
            let content = try await driver.observe(window)
            driverReady = content.elements.contains { $0.role == "AXButton" && $0.label == "Press" }
            seen = "\(content.elements.count) elements, press button \(driverReady), complete \(content.isComplete)"
        } catch {
            seen = "\(error)"
        }
        let ms = (at - began) * 1000, tookMs = (ProcessInfo.processInfo.systemUptime - at) * 1000 - rawMs
        return Sample(ms: ms, isRawReady: raw.isReady, isDriverReady: driverReady, detail: [
            "ms": Int(ms.rounded()), "windows": raw.titles, "windowsError": Int(raw.windowsError), "main": raw.main ?? "none",
            "mainError": Int(raw.mainError), "childrenError": Int(raw.childrenError), "button": raw.button ?? "none",
            "answers": raw.answers.mapValues(\.rows), "unread": raw.answers.mapValues(\.unread),
            "rawTookMs": Int(rawMs.rounded()), "driver": seen, "driverTookMs": Int(tookMs.rounded()),
        ])
    }

    private nonisolated static func look(_ pid: pid_t) -> Raw {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var raw = Raw()
        let shown = LiveFocusHands.elements(app, kAXWindowsAttribute)
        raw.windowsError = shown.error
        var windows: [String: AXUIElement] = [:]
        for window in shown.found {
            AXUIElementSetMessagingTimeout(window, 0.25)
            if let title = LiveFocusHands.string(window, kAXTitleAttribute) { windows[title] = window }
        }
        raw.titles = windows.keys.sorted()
        var main: CFTypeRef?
        raw.mainError = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &main).rawValue
        if let main, CFGetTypeID(main) == AXUIElementGetTypeID() {
            raw.main = LiveFocusHands.string(main as! AXUIElement, kAXTitleAttribute)
        }
        if let b = windows["B"] {
            let content = LiveFocusHands.elements(b, kAXChildrenAttribute)
            raw.childrenError = content.error
            let button = content.found.first { LiveFocusHands.string($0, kAXRoleAttribute) == kAXButtonRole }
            raw.button = button.map { LiveFocusHands.string($0, kAXTitleAttribute) ?? "" }
            raw.answers["window B"] = Answers(b)
            if let button { raw.answers["button"] = Answers(button) }
            if let field = content.found.first(where: { LiveFocusHands.string($0, kAXRoleAttribute) == kAXTextFieldRole }) {
                raw.answers["field"] = Answers(field)
            }
        }
        return raw
    }
}
