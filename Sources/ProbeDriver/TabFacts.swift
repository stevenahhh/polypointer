import ApplicationServices
import Foundation

/// `catalog tabs`: B and C of ProbeTarget become tabs of one window. After every step it writes what the
/// window server and accessibility say into the log, three times, because either may be late. It judges
/// nothing: exit code 1 means only that ProbeTarget did not do a step.
@MainActor
final class TabFacts {
    private static let maxDepth = 4
    private let session: TargetSession
    private let log: GateLog
    private let names: [Int: String]
    private let app: AXUIElement
    /// Every window element so far, so that the log can say whether one came back or stopped answering.
    private var elements: [AXUIElement] = []

    init(session: TargetSession, log: GateLog, numbers: [String: Int]) {
        self.session = session
        self.log = log
        names = Dictionary(uniqueKeysWithValues: numbers.map { ($0.value, $0.key) })
        app = AXUIElementCreateApplication(session.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
    }

    func record() async -> Bool {
        await snapshots("before")
        var isDone = await step("B and C joined", ["cmd": "tabs", "op": "join"])
        if isDone {
            for name in ["B", "C"] {
                isDone = await step("\(name) selected", ["cmd": "tabs", "op": "select", "win": name]) && isDone
            }
            isDone = await move() && isDone
            isDone = await step("B selected after the move", ["cmd": "tabs", "op": "select", "win": "B"]) && isDone
            isDone = await openTab() && isDone
        }
        let separate = ["cmd": "tabs", "op": "separate"]
        // The tab bar goes a little later than the tabs, and the frames can be restored only then.
        let isSeparated = await step("separated", separate) ? true : await step("separated again", separate)
        return isDone && isSeparated
    }

    private func move() async -> Bool {
        let frames = await session.request(["cmd": "state"])?.fields["frames"] as? [String: [String: Double]]
        guard let c = frames?["C"], let x = c["x"], let y = c["y"], let w = c["w"], let h = c["h"] else { return false }
        return await step("C moved while selected", ["cmd": "frame", "win": "C", "x": x - 40, "y": y + 40, "w": w, "h": h])
    }

    /// A new tab with the title of the selected one. It looks from before the tab opens, and logs every look that
    /// differs from the one before. Accessibility is asked first: what it shows and the window server then does
    /// not list is late there. "ms" counts from the first look.
    private func openTab() async -> Bool {
        let reply = await session.request(["cmd": "tabs", "op": "open", "afterMs": 100])
        guard reply?.bool("ok") == true else { return false }
        let start = ContinuousClock.now
        var last: Data?, looks = 0
        while start.duration(to: .now) < .milliseconds(1500) {
            let ms = (start.duration(to: .now) / .milliseconds(1)).rounded()
            var sides: [String: Any] = ["accessibility": shown()]
            sides["windowServer"] = listed()
            looks += 1
            let seen = try? JSONSerialization.data(withJSONObject: sides, options: .sortedKeys)
            if seen != last { log.note("new tab with the title of B", detail: sides.merging(["ms": ms]) { $1 }) }
            last = seen
            try? await Task.sleep(for: .milliseconds(5))
        }
        log.note("new tab with the title of B", detail: ["looks": looks])
        return await step("new tab closed", ["cmd": "tabs", "op": "closeNew"])
    }

    private func step(_ name: String, _ command: [String: Any]) async -> Bool {
        let reply = await session.request(command)
        // "t" would show when this Mac was started, and the others say nothing about tabs.
        let facts = reply?.fields.filter { !["t", "seq", "id", "ev"].contains($0.key) }
        log.note(name, detail: ["reply": facts ?? ["error": "no answer"]])
        await snapshots(name)
        return reply?.bool("ok") == true
    }

    private func snapshots(_ name: String) async {
        for wait in [0, 250, 750] {
            try? await Task.sleep(for: .milliseconds(wait))
            log.note(name, detail: bothSides())
        }
    }

    func bothSides() -> [String: Any] { ["windowServer": listed(), "accessibility": shown()] }

    private func listed() -> [[String: Any]] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.filter { $0[kCGWindowOwnerPID] as? pid_t == session.pid }.map { entry in
            let number = entry[kCGWindowNumber] as? Int ?? -1
            let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            return [
                "number": number, "window": names[number] ?? NSNull(), "title": entry[kCGWindowName] as? String ?? NSNull(),
                "layer": entry[kCGWindowLayer] as? Int ?? NSNull(), "onScreen": entry[kCGWindowIsOnscreen] as? Bool ?? NSNull(),
                "frame": frame.map(Self.json) ?? NSNull(),
            ] as [String: Any]
        }
    }

    private func shown() -> [String: Any] {
        let windows = children(kAXWindowsAttribute, of: app)
        for window in windows.found where !elements.contains(where: { CFEqual($0, window) }) { elements.append(window) }
        return [
            "error": Int(windows.error.rawValue),
            "windows": windows.found.map { window -> [String: Any] in
                var facts = facts(about: window, [kAXTitleAttribute, kAXSubroleAttribute, kAXMinimizedAttribute, kAXMainAttribute])
                facts["element"] = elements.firstIndex { CFEqual($0, window) } ?? -1
                facts["frame"] = frame(of: window)
                facts["children"] = children(kAXChildrenAttribute, of: window).found.map(role)
                facts["tabGroups"] = tabGroups(in: window, path: [])
                return facts
            },
            "elementErrors": elements.map { Int(copy(kAXRoleAttribute, of: $0).error.rawValue) },
        ]
    }

    private func tabGroups(in element: AXUIElement, path: [String]) -> [[String: Any]] {
        guard path.count < Self.maxDepth else { return [] }
        return children(kAXChildrenAttribute, of: element).found.flatMap { child -> [[String: Any]] in
            let path = path + [role(child)]
            guard path.last == kAXTabGroupRole else { return tabGroups(in: child, path: path) }
            let tabs = children(kAXTabsAttribute, of: child)
            return [[
                "path": path, "tabsError": Int(tabs.error.rawValue), "tabs": tabs.found.map(entry),
                "children": children(kAXChildrenAttribute, of: child).found.map(entry),
            ]]
        }
    }

    private func entry(_ element: AXUIElement) -> [String: Any] {
        facts(about: element, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute])
    }

    /// The value of each attribute, or the number of the error.
    private func facts(about element: AXUIElement, _ attributes: [String]) -> [String: Any] {
        Dictionary(uniqueKeysWithValues: attributes.map { name in
            let (error, value) = copy(name, of: element)
            if let text = value as? String { return (name, text) }
            if let number = value as? NSNumber { return (name, number) }
            return (name, ["error": Int(error.rawValue)])
        })
    }

    private func frame(of element: AXUIElement) -> Any {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = copy(kAXPositionAttribute, of: element).value, CFGetTypeID(position) == AXValueGetTypeID(),
              let extent = copy(kAXSizeAttribute, of: element).value, CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size)
        else { return NSNull() }
        return Self.json(CGRect(origin: origin, size: size))
    }

    private func role(_ element: AXUIElement) -> String { copy(kAXRoleAttribute, of: element).value as? String ?? "none" }

    private func children(_ attribute: String, of element: AXUIElement) -> (error: AXError, found: [AXUIElement]) {
        let (error, value) = copy(attribute, of: element)
        return (error, value as? [AXUIElement] ?? [])
    }

    private func copy(_ attribute: String, of element: AXUIElement) -> (error: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, value)
    }

    private static func json(_ rect: CGRect) -> [String: Double] {
        ["x": Double(rect.minX), "y": Double(rect.minY), "w": Double(rect.width), "h": Double(rect.height)]
    }
}
