import SeatCore

/// Translates a key press into the parameters of `Input.dispatchKeyEvent`.
enum KeyTable {
    struct Stroke: Hashable, Sendable {
        let down: JSONValue
        let up: JSONValue
        /// Lets go of the key without setting anything off. Space presses a button only when it goes up, and a key
        /// without a name ends that.
        let letGo: JSONValue
        /// Whether the key can enter a character, which a secure field must not get from an agent.
        let entersText: Bool
    }

    private static let named: [String: (key: String, code: Int, text: String?)] = [
        "return": ("Enter", 13, "\r"), "enter": ("Enter", 13, "\r"), "tab": ("Tab", 9, nil),
        "escape": ("Escape", 27, nil), "backspace": ("Backspace", 8, nil), "delete": ("Delete", 46, nil),
        "home": ("Home", 36, nil), "end": ("End", 35, nil), "pageup": ("PageUp", 33, nil), "pagedown": ("PageDown", 34, nil),
        "arrowleft": ("ArrowLeft", 37, nil), "arrowup": ("ArrowUp", 38, nil), "arrowright": ("ArrowRight", 39, nil),
        "arrowdown": ("ArrowDown", 40, nil),
    ]

    /// On a Mac, editing shortcuts are commands that the browser must be told by name. Copy, cut and
    /// paste are left out on purpose: they would use the person's clipboard.
    private static func editingCommand(for press: KeyPress) -> String? {
        switch (press.key.lowercased(), press.modifiers) {
        case ("a", [.command]): "selectAll"
        case ("z", [.command]): "undo"
        case ("z", [.command, .shift]): "redo"
        default: nil
        }
    }

    /// Nil for a key this table does not know.
    static func stroke(for press: KeyPress) -> Stroke? {
        let bits: [KeyModifier: Int] = [.option: 1, .control: 2, .command: 4, .shift: 8]
        let modifiers = press.modifiers.reduce(0) { $0 + (bits[$1] ?? 0) }
        var fields: [String: JSONValue] = ["modifiers": .number(Double(modifiers))]
        let text: String?

        if let key = named[press.key.lowercased()] {
            fields["key"] = .string(key.key)
            fields["code"] = .string(key.key)
            fields["windowsVirtualKeyCode"] = .number(Double(key.code))
            text = key.text
        } else if press.key.lowercased() == "space" || press.key == " " {
            fields["key"] = " "
            fields["code"] = "Space"
            fields["windowsVirtualKeyCode"] = 32
            text = " "
        } else if press.key.utf8.count == 1, let byte = press.key.utf8.first, (33...126).contains(byte) {
            let upper = press.key.uppercased()
            let shown = press.modifiers.contains(.shift) ? upper : press.key
            let isLetter = ("A"..."Z").contains(upper)
            if isLetter || ("0"..."9").contains(upper) {
                fields["code"] = .string((isLetter ? "Key" : "Digit") + upper)
                fields["windowsVirtualKeyCode"] = .number(Double(upper.utf8.first ?? 0))
            }
            fields["key"] = .string(shown)
            text = shown
        } else {
            return nil
        }

        let isShortcut = !press.modifiers.isDisjoint(with: [.command, .control, .option])
        var down = fields
        if let text, !isShortcut {
            down["type"] = "keyDown"
            down["text"] = .string(text)
        } else {
            down["type"] = "rawKeyDown"
        }
        if let command = editingCommand(for: press) { down["commands"] = [.string(command)] }
        var up = fields
        up["type"] = "keyUp"
        let isSpace = fields["code"] == "Space"
        return Stroke(down: .object(down), up: .object(up), letGo: isSpace ? ["type": "keyUp"] : .object(up), entersText: !isShortcut && text != nil && text != "\r")
    }
}
