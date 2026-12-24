import AppKit

extension ProbeApp {
    /// Runs every command that answers or compares a frame while a layout is pending that makes A and C
    /// grow, and compares the answer with the frames after the next layout.
    func checkFrames() -> Bool {
        RecordingWindow.isNeverShown = true
        makeWindows()
        var problems: [String] = []
        if NSWindow.allowsAutomaticWindowTabbing { problems.append("macOS may show the windows as tabs of one window") }

        leaveLayoutPending()
        let early = frames()
        layOut()
        if frames()["A"] == early["A"] { problems.append("no layout was pending, so this check proves nothing") }

        let commands: [(name: String, arguments: [String: Any])] = [
            ("state", [:]), ("layout", [:]), ("canvas", ["win": "A"]), ("controls", ["win": "A", "on": true]),
            ("frame", ["win": "A", "x": 300, "y": 200, "w": 480, "h": 200]), ("swap", ["win": "A", "with": "B"]),
            ("swap", ["win": "A", "with": "C"]), ("arrange", ["win": "A", "like": "B"]), ("arrange", ["win": "A", "like": "C"]),
            ("cover", ["win": "B", "by": "A"]), ("restore", ["win": "A"]), ("markers", ["win": "B", "on": true]),
            ("fill", ["win": "B", "color": "FF8000"]), ("markers", ["win": "B", "on": false]), ("fill", ["win": "B"]),
        ]
        for (name, arguments) in commands {
            leaveLayoutPending()
            let reply = name == "state" ? state() : perform(name, arguments)
            let answered = frames()
            layOut()
            let settled = frames()
            if answered != settled { problems.append("\(name): the layout was not done") }
            if let error = reply["error"] { problems.append("\(name): \(error)") }
            problems += wrongAnswers(name, arguments, reply, settled)
        }
        for problem in problems { FileHandle.standardError.write(Data("ProbeTarget: \(problem)\n".utf8)) }
        FileHandle.standardError.write(Data("ProbeTarget: \(commands.count) frame commands, \(problems.count) problems\n".utf8))
        return problems.isEmpty
    }

    private func wrongAnswers(
        _ name: String, _ arguments: [String: Any], _ reply: [String: Any], _ frames: [String: [String: Double]]
    ) -> [String] {
        let win = arguments["win"] as? String ?? ""
        switch name {
        case "state":
            return reply["frames"] as? [String: [String: Double]] == frames ? [] : ["state: wrong frames"]
        case "layout":
            let answers = reply["windows"] as? [String: [String: Any]] ?? [:]
            return windows.filter { target in
                answers[target.name]?["frame"] as? [String: Double] != frames[target.name]
                    || answers[target.name]?["canvas"] as? [String: Double] != canvas(of: target)
            }.map { "layout: wrong frame or canvas of \($0.name)" }
        case "canvas":
            return rect(reply) == windows.first { $0.name == win }.flatMap(canvas) ? [] : ["canvas: wrong frame"]
        case "cover":
            let by = arguments["by"] as? String ?? ""
            return reply["coverFrame"] as? [String: Double] == frames[by] ? [] : ["cover: wrong frame"]
        case "swap":
            // Both grew before they were swapped, so the sizes say whether each took the other's.
            let other = arguments["with"] as? String ?? ""
            let isSwapped = needsRoom(win) == needsRoom(other)
            return reply["ok"] as? Bool == isSwapped ? [] : ["swap with \(other): answered ok \(!isSwapped)"]
        case "arrange":
            let like = arguments["like"] as? String ?? ""
            let isEqual = frames[win] == frames[like]
            return reply["ok"] as? Bool == isEqual ? [] : ["arrange like \(like): answered ok \(!isEqual)"]
        default:
            return rect(reply) == frames[win] ? [] : ["\(name): wrong frame"]
        }
    }

    /// A and C have more controls than B, so they cannot take its height.
    private func needsRoom(_ name: String) -> Bool { name != "B" }

    private func leaveLayoutPending() {
        for (index, target) in windows.enumerated() {
            target.showPlate(markers: false, color: nil)
            target.showControls(false)
            target.window.layoutIfNeeded()
            let origin = NSPoint(x: 160 + 60 * Double(index), y: 220 + 60 * Double(index))
            target.window.setFrame(NSRect(origin: origin, size: NSSize(width: 480, height: 100)), display: false)
            target.window.layoutIfNeeded()
            if needsRoom(target.name) { target.showControls(true) }
        }
    }

    private func frames() -> [String: [String: Double]] {
        Dictionary(uniqueKeysWithValues: windows.map { ($0.name, Self.json(Self.flip($0.window.frame))) })
    }

    private func canvas(of target: ProbeWindow) -> [String: Double]? {
        target.canvasFrame.map { Self.json(Self.flip($0)) }
    }

    private func rect(_ reply: [String: Any]) -> [String: Double]? {
        let sides = reply.filter { ["x", "y", "w", "h"].contains($0.key) }.compactMapValues { $0 as? Double }
        return sides.count == 4 ? sides : nil
    }
}
