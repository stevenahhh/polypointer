import MCP
import SeatCore

/// Why a tool call gave no result; the agent receives the code and the message.
struct ToolProblem: Error {
    let code: String
    let message: String
    /// The cause of a stop, in the words a receipt uses for it.
    var reason: String?

    /// Answered with the protocol error -32602 instead of a result, before anything is performed.
    static let invalidArguments = "invalid_arguments"

    static func invalid(_ message: String) -> ToolProblem { ToolProblem(code: invalidArguments, message: message) }
}

/// Reads the arguments of one call. An argument the tool does not declare is an error, so an agent
/// never believes that something like a guard plan or a lower risk was accepted.
struct ToolArguments {
    private let values: [String: Value]

    init(_ values: [String: Value], allowed: Set<String>) throws(ToolProblem) {
        guard allowed.isSuperset(of: values.keys) else {
            let names = allowed.sorted().joined(separator: ", ")
            throw .invalid(names.isEmpty ? "This takes no arguments." : "Unknown argument. Allowed here: \(names).")
        }
        self.values = values
    }

    func string(_ key: String) throws(ToolProblem) -> String? {
        guard let value = values[key] else { return nil }
        guard let string = value.stringValue else { throw .invalid("'\(key)' must be a string.") }
        return string
    }

    func requiredString(_ key: String) throws(ToolProblem) -> String {
        guard let string = try string(key), !string.isEmpty else { throw .invalid("'\(key)' must be a non-empty string.") }
        return string
    }

    func bool(_ key: String) throws(ToolProblem) -> Bool {
        guard let value = values[key] else { return false }
        guard let bool = value.boolValue else { throw .invalid("'\(key)' must be true or false.") }
        return bool
    }

    func number(_ key: String) throws(ToolProblem) -> Double? {
        guard let value = values[key] else { return nil }
        guard let number = value.numberValue, number.isFinite else { throw .invalid("'\(key)' must be a finite number.") }
        return number
    }

    func windowID() throws(ToolProblem) -> UInt32 {
        guard let id = values["window_id"]?.intValue.flatMap({ UInt32(exactly: $0) }) else {
            throw .invalid("'window_id' must be a window_id from windows_list.")
        }
        return id
    }

    func target(_ key: String) throws(ToolProblem) -> Target? {
        guard let value = values[key] else { return nil }
        guard let object = value.objectValue else { throw .invalid("'\(key)' must be an object.") }
        let fields = try ToolArguments(object, allowed: ["element", "x", "y"])
        switch (try fields.string("element"), try fields.number("x"), try fields.number("y")) {
        case (let element?, nil, nil) where !element.isEmpty: return .element(ElementRef(token: element))
        case (nil, let x?, let y?): return .point(WindowPoint(x: x, y: y))
        default: throw .invalid("'\(key)' needs either 'element' or both 'x' and 'y'.")
        }
    }

    func requiredTarget(_ key: String) throws(ToolProblem) -> Target {
        guard let target = try target(key) else { throw .invalid("'\(key)' is required.") }
        return target
    }

    func condition(_ key: String) throws(ToolProblem) -> Condition? {
        guard let value = values[key] else { return nil }
        guard let object = value.objectValue else { throw .invalid("'\(key)' must be an object.") }
        let fields = try ToolArguments(object, allowed: ["kind", "text", "within"])
        let kind = try fields.string("kind")
        guard let kind = Condition.Kind.allCases.first(where: { $0.toolName == kind }) else {
            throw .invalid("The 'kind' of '\(key)' must be text_present or text_absent.")
        }
        let within = fields.values["within"] == nil ? nil : ElementRef(token: try fields.requiredString("within"))
        guard let condition = Condition(kind, text: try fields.requiredString("text"), within: within) else {
            throw .invalid("The 'text' of '\(key)' must not be empty.")
        }
        return condition
    }

    /// "Cmd+S" means the key without Shift, so the rating and every driver get the same key for it.
    func keyPress() throws(ToolProblem) -> KeyPress {
        let key = try requiredString("key"), modifiers = try modifiers()
        let isCapital = key.utf8.count == 1 && ("A"..."Z").contains(key)
        let isSameWithoutCapital = isCapital && modifiers.contains(.command) && !modifiers.contains(.shift)
        return KeyPress(key: isSameWithoutCapital ? key.lowercased() : key, modifiers: modifiers)
    }

    private func modifiers() throws(ToolProblem) -> Set<KeyModifier> {
        guard let value = values["modifiers"] else { return [] }
        guard let names = value.arrayValue else { throw .invalid("'modifiers' must be a list.") }
        var modifiers: Set<KeyModifier> = []
        for name in names {
            guard let modifier = KeyModifier.allCases.first(where: { $0.toolName == name.stringValue }) else {
                throw .invalid("'modifiers' accepts command, option, control and shift.")
            }
            modifiers.insert(modifier)
        }
        return modifiers
    }

    func dragKind() throws(ToolProblem) -> DragKind {
        switch try string("kind") {
        case "html5": return .html5
        case "pointer": return .pointer
        default: throw .invalid("'kind' must be html5 or pointer.")
        }
    }

    /// The engine takes the higher of this and its own rating, so `false` lowers nothing.
    func declaredRisk() throws(ToolProblem) -> RiskLevel { try bool("risky") ? .risky : .safe }
}

extension Condition.Kind {
    var toolName: String {
        switch self {
        case .textPresent: "text_present"
        case .textAbsent: "text_absent"
        }
    }
}

extension KeyModifier {
    var toolName: String {
        switch self {
        case .command: "command"
        case .option: "option"
        case .control: "control"
        case .shift: "shift"
        }
    }
}
