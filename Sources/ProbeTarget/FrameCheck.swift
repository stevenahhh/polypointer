import AppKit

extension ProbeApp {
    /// Runs every command that answers or compares a frame while a layout is pending that makes A and C
    /// grow, and compares the answer with the frames after the next layout.
    func checkFrames() -> Bool {
        RecordingWindow.isNeverShown = true
        var problems = checkPlaces()
        if NSWindow.allowsAutomaticWindowTabbing { problems.append("macOS may show the windows as tabs of one window") }
        makeWindows(in: NSRect(x: 0, y: 0, width: 1800, height: 1130))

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
            ("checkBox", ["win": "B", "on": true]), ("checkBox", ["win": "B", "on": false]),
            ("toolbar", ["win": "B", "on": true]), ("toolbar", ["win": "B", "on": false]),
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
        // Joining could show a window, so only the refusals are checked here.
        for arguments in [["op": "select", "win": "B"], ["op": "open"], ["op": "closeNew"], ["op": "separate"], ["op": "other"]] where perform("tabs", arguments)["error"] == nil {
            problems.append("tabs \(arguments): not refused although nothing is joined")
        }
        if NSWindow.allowsAutomaticWindowTabbing { problems.append("a command turned automatic tabs on") }
        for problem in problems { FileHandle.standardError.write(Data("ProbeTarget: \(problem)\n".utf8)) }
        FileHandle.standardError.write(Data("ProbeTarget: \(commands.count) frame commands and the start places, \(problems.count) problems\n".utf8))
        return problems.isEmpty
    }

    /// The start places on displays that this Mac need not have, in AppKit's coordinates.
    private func checkPlaces() -> [String] {
        let displays: [(name: String, visible: NSRect)] = [
            ("1280 x 800 with menu bar and Dock", NSRect(x: 0, y: 80, width: 1280, height: 683)),
            ("1280 x 800 with a Dock at the left", NSRect(x: 80, y: 0, width: 1200, height: 763)),
            ("1512 x 982", NSRect(x: 0, y: 0, width: 1512, height: 944)),
            ("1800 x 1169", NSRect(x: 0, y: 0, width: 1800, height: 1130)),
            ("1800 x 1169 with edges between two points", NSRect(x: 0.5, y: 0.25, width: 1799.25, height: 1129.5)),
            ("2560 x 1440", NSRect(x: 0, y: 70, width: 2560, height: 1345)),
            ("a second one to the left", NSRect(x: -1920, y: 200, width: 1920, height: 1055)),
            ("a second one above", NSRect(x: 300, y: 1169, width: 1280, height: 763)),
        ]
        var problems: [String] = []
        for (name, visible) in displays {
            makeWindows(in: visible)
            if let problem = placeProblem() { problems.append("\(name): \(problem)") }
            guard windows.count == 3, let canvas = windows[1].canvasFrame else { return problems + ["\(name): no canvas"] }
            let (a, b, c) = (windows[0].window.frame, windows[1].window.frame, windows[2].window.frame)
            let covered = canvas.intersection(a)
            // The same limits as in FocusSpot.find of ProbeDriver.
            if covered.width <= 20 || covered.height <= 20 { problems.append("\(name): B's canvas is not under A") }
            if canvas.maxX - a.maxX <= 20 { problems.append("\(name): no part of B's canvas is to the right of A") }
            if c.intersects(a) || c.intersects(b) { problems.append("\(name): C is not apart") }
            windows.forEach { $0.showControls(true) }
            layOut()
            for target in windows where !visible.contains(target.window.frame) {
                problems.append("\(name): \(target.name) with its controls leaves the display")
            }
        }
        makeWindows(in: NSRect(x: 0, y: 0, width: 1024, height: 550))
        if placeProblem()?.contains("1024 x 550") != true { problems.append("a display that is too small is not reported") }
        return problems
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
                    || answers[target.name]?["button"] as? [String: Double] != target.buttonFrame.map { Self.json(Self.flip($0)) }
                    || answers[target.name]?["buttonAcceptsFirstMouse"] as? Bool != true
            }.map { "layout: wrong frame, canvas or button of \($0.name), or its button refuses the first click" }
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
