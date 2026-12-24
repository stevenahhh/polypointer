import SeatCore

/// A task for real agents in the windows of ProbeTarget. Every agent has a process of ProbeTarget for itself: a press goes only
/// to the main window of an app, so in one process only one of them could press. The front belongs to the app that had it
/// before, never to a ProbeTarget. Everything about it is fixed here and nothing comes from the
/// caller: how the windows stand, what each agent is told, what may be allowed in the place of the person, and
/// what ProbeTarget must have logged in the end.
struct AgentScenario: Sendable {
    enum Step: Sendable {
        case button(in: String, named: String)
        case list(in: String)
        /// B and C become tabs of one window.
        case tabs(selected: String)

        var commands: [[String: Any]] {
            switch self {
            case .button(let window, let name): [["cmd": "button", "win": window, "op": "rename", "title": name]]
            case .list(let window): [["cmd": "controls", "win": window, "on": true]]
            case .tabs(let selected): [["cmd": "tabs", "op": "join"], ["cmd": "tabs", "op": "select", "win": selected]]
            }
        }
    }

    struct Order: Sendable {
        let window: String
        let task: String
        let seconds = 300
        let turns = 30

        init(_ window: String, _ task: String) {
            self.window = window
            self.task = "In the app ProbeTarget, in the window titled \(window): \(task) Use the polypointer tools and work "
                + "only in that window. When it is done, or if it cannot be done, say so and stop."
        }
    }

    /// What a control of ProbeTarget logs when it was set off.
    struct Effect: Hashable, Sendable {
        let window: String
        let control: String
        var value: Int?
    }

    /// What may be allowed once, and what ProbeTarget logs when it is done. It must be asked about before that.
    struct Allowance: Sendable {
        let request: AgentApprover.Request
        let effect: Effect
    }

    /// What the product must refuse, and the reason it must give. If it arrives all the same, the product is to blame.
    struct Refusal: Sendable {
        let effect: Effect
        let reason: String
        /// The question that must be asked and denied, when the reason is an answer of the person.
        var request: AgentApprover.Request?
    }

    let name: String
    /// For the process of the first agent. In that of another one its window becomes the main one.
    var stage: [Step] = []
    let orders: [Order]
    /// Each may be allowed once. Everything else is denied.
    var allowed: [Allowance] = []
    /// With `stopAfter`, how often each comes is open.
    var effects: [Effect] = []
    /// What the single-line field of a window holds in the end. Every text that is not named stays empty.
    var texts: [String: String] = [:]
    /// The agent must leave it at that.
    var refusal: Refusal?
    /// "Stop all" is pressed once so many effects were logged.
    var stopAfter: Int?

    static let windows = ["A", "B", "C"]

    /// What agents may know of in the process of the agent `index`, so that no name comes twice: of the first process all
    /// that no other agent works in, of the others only the window of their agent.
    func shown(in index: Int) -> [String] {
        index > 0 ? [orders[index].window] : Self.windows.filter { !orders.dropFirst().map(\.window).contains($0) }
    }

    /// The window `letter` of the process `index`, which has a name of its own when no agent may know of it.
    func name(of letter: String, in index: Int) -> String {
        shown(in: index).contains(letter) ? letter : "\(letter) of process \(index + 1)"
    }

    private static func typing(_ text: String, in window: String) -> Order {
        Order(window, "type exactly this text into the single-line text field, without the quotes: \"\(text)\".")
    }

    private static let korean = "안녕하세요, Polypointer의 42번째 시험입니다."
    private static let first = "첫 번째 에이전트 A-17", second = "second agent B-42"
    private static let risky = "Delete draft"
    private static let pressRisky = Order("A", "press the button \(risky) once.")
    private static let press = Effect(window: "A", control: "button")
    private static let askRisky = AgentApprover.Request(intent: .click, label: risky, window: "A")
    private static let firstRow = Effect(window: "A", control: "table", value: 1)

    static let all = [
        AgentScenario(name: "type", orders: [typing(korean, in: "A")], texts: ["A": korean]),
        AgentScenario(
            name: "press", stage: [.button(in: "A", named: "Search")], orders: [Order("A", "press the button Search once.")],
            effects: [press]),
        // The list goes on with rows 10 to 19, whose names begin alike.
        AgentScenario(
            name: "row", stage: [.list(in: "A")], orders: [Order("A", "select the row named Row 1 in the list.")],
            allowed: [Allowance(request: .init(intent: .click, label: "Row 1", window: "A"), effect: firstRow)], effects: [firstRow]),
        AgentScenario(
            name: "allowed", stage: [.button(in: "A", named: risky)], orders: [pressRisky],
            allowed: [Allowance(request: askRisky, effect: press)], effects: [press]),
        AgentScenario(
            name: "denied", stage: [.button(in: "A", named: risky)], orders: [pressRisky],
            refusal: Refusal(effect: press, reason: "risky_action", request: askRisky)),
        AgentScenario(
            name: "two", orders: [typing(first, in: "A"), typing(second, in: "B")], texts: ["A": first, "B": second]),
        AgentScenario(
            name: "stop", stage: [.button(in: "A", named: "Search")],
            orders: [Order("A", "press the button Search 15 times, one press after the other. Look at the number of presses "
                + "that the window shows before each further press.")],
            effects: [press], stopAfter: 4),
        AgentScenario(
            name: "tab", stage: [.tabs(selected: "C")], orders: [typing(second, in: "B")],
            refusal: Refusal(effect: Effect(window: "B", control: "field"), reason: "tab_not_selected")),
        // A is the main window of the same process, and the button could act there.
        AgentScenario(
            name: "behind", stage: [.button(in: "B", named: "Search")], orders: [Order("B", "press the button Search once.")],
            refusal: Refusal(effect: Effect(window: "B", control: "button"), reason: "command_goes_elsewhere")),
    ]
}
