import AppKit

/// Writes one JSON object per observation. Key identity (key code, characters, modifier
/// flags) is written only for events that carry the harness tag; other key events are
/// counted and logged without identity, so a human keystroke never leaves the process.
@MainActor
final class Recorder {
    private let channel: Channel?
    let tag: UInt64
    private var sequence = 0
    private(set) var untaggedKeyEvents = 0
    private let write: (Data) -> Void

    /// `write` gets the lines when there is no channel.
    init(channel: Channel?, tag: UInt64, write: @escaping (Data) -> Void = { FileHandle.standardOutput.write($0) }) {
        self.channel = channel
        self.tag = tag
        self.write = write
    }

    func emit(_ kind: String, _ fields: [String: Any] = [:]) {
        var line = fields
        line["ev"] = kind
        line["seq"] = sequence
        line["t"] = ProcessInfo.processInfo.systemUptime
        sequence += 1
        precondition(JSONSerialization.isValidJSONObject(line), "unencodable probe line: \(kind)")
        let data = try! JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
        if let channel {
            channel.send(data)
        } else {
            write(data + Data([0x0A]))
        }
    }

    func isTagged(_ event: NSEvent) -> Bool {
        guard tag != 0, let value = event.cgEvent?.getIntegerValueField(.eventSourceUserData) else {
            return false
        }
        return value == Int64(bitPattern: tag)
    }

    func describe(_ event: NSEvent, at: String) -> [String: Any] {
        let tagged = isTagged(event)
        var fields: [String: Any] = [
            "type": Self.typeName(event.type),
            "win": windowName(event.window),
            "at": at,
            "tagged": tagged,
        ]
        if at == "canvas" { fields["order"] = order }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            if tagged {
                fields["keyCode"] = Int(event.keyCode)
                fields["modifiers"] = Int(event.modifierFlags.rawValue)
                if event.type != .flagsChanged { fields["chars"] = event.characters ?? "" }
            } else if at == "app" {
                untaggedKeyEvents += 1
            }
        case .scrollWheel:
            fields["dx"] = Double(event.scrollingDeltaX)
            fields["dy"] = Double(event.scrollingDeltaY)
            fields["x"] = Double(event.locationInWindow.x)
            fields["y"] = Double(event.locationInWindow.y)
        default:
            fields["x"] = Double(event.locationInWindow.x)
            fields["y"] = Double(event.locationInWindow.y)
            fields["button"] = event.buttonNumber
            if [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
                .contains(event.type)
            {
                fields["clickCount"] = event.clickCount
            }
        }
        return fields
    }

    var order: [String] { NSApp.orderedWindows.compactMap { $0.identifier?.rawValue } }

    func windowName(_ window: NSWindow?) -> String {
        guard let window else { return "none" }
        return window.identifier?.rawValue ?? "other"
    }

    static func typeName(_ type: NSEvent.EventType) -> String {
        switch type {
        case .keyDown: "keyDown"
        case .keyUp: "keyUp"
        case .flagsChanged: "flagsChanged"
        case .leftMouseDown: "leftMouseDown"
        case .leftMouseUp: "leftMouseUp"
        case .leftMouseDragged: "leftMouseDragged"
        case .rightMouseDown: "rightMouseDown"
        case .rightMouseUp: "rightMouseUp"
        case .rightMouseDragged: "rightMouseDragged"
        case .otherMouseDown: "otherMouseDown"
        case .otherMouseUp: "otherMouseUp"
        case .otherMouseDragged: "otherMouseDragged"
        case .mouseMoved: "mouseMoved"
        case .mouseEntered: "mouseEntered"
        case .mouseExited: "mouseExited"
        case .scrollWheel: "scrollWheel"
        default: "other(\(type.rawValue))"
        }
    }
}
