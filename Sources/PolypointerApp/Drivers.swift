import MCPHost
import SeatCore
import SeatEngine
import SystemKit

/// The code that reads and operates windows. A driver is added here and nowhere else. Until then its
/// place stays empty: the engine refuses what no backend offers, and reading elements fails.
struct Drivers: Sendable {
    var backends: [any InputBackend] = []
    /// The first one that reads a window is asked about it.
    var readers: [any WindowReader] = []
    var guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy()
    /// The gated features whose code is part of this build.
    var gated: Set<Gate> = []

    /// Todos 11, 12, 14 and 15 add theirs.
    static let included = Drivers()

    func reader(of window: WindowRef) -> (any WindowReader)? { readers.first { $0.reads(window) } }
}

/// What the app needs from a driver besides acting.
protocol WindowReader: Sendable {
    func reads(_ window: WindowRef) -> Bool
    func elements(of window: WindowRef) async throws(PerceptionError) -> [ObservedElement]
    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation
    /// Nil when the target is not known.
    func facts(about target: Target?, in window: WindowRef) async -> TargetFacts?
}

/// What a driver found out about a target. Nil always means "not known".
struct TargetFacts: Sendable {
    enum Form: Sendable {
        case none, unknown
        case known(posts: Bool?, asksPassword: Bool?, asksPayment: Bool?, defaultButtonLabel: String?)
    }

    var identity: String
    var role: String
    var roleOrigin: RiskTarget.RoleOrigin?
    var clickHandlers: RiskTarget.ClickHandlers?
    var takesInsertedText: Bool?
    var label: String?
    var visibleText: String?
    var isSecure: Bool?
    var isDefaultButton: Bool?
    var submitsForm: Bool?
    var form = Form.unknown
}

extension RiskTarget {
    /// Whatever is not known takes the value that makes the action riskier.
    init(_ facts: TargetFacts) {
        let form: Form? = switch facts.form {
        case .none: nil
        case .unknown: Form(posts: true, asksPassword: true, asksPayment: true, defaultButtonLabel: nil)
        case .known(let posts, let password, let payment, let button):
            Form(posts: posts ?? true, asksPassword: password ?? true, asksPayment: payment ?? true, defaultButtonLabel: button)
        }
        self.init(
            identity: facts.identity, role: facts.role, roleOrigin: facts.roleOrigin ?? .page,
            clickHandlers: facts.clickHandlers ?? .unknown, takesInsertedText: facts.takesInsertedText ?? false,
            label: facts.label, visibleText: facts.visibleText, isSecure: facts.isSecure ?? true,
            isDefaultButton: facts.isDefaultButton ?? true, submitsForm: facts.submitsForm ?? true, form: form
        )
    }
}

struct RiskTargets: RiskTargetResolving {
    let drivers: Drivers

    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget? {
        await drivers.reader(of: window)?.facts(about: target, in: window).map { RiskTarget($0) }
    }
}

/// For a build without any backend. The engine asks for a rating before it looks for a backend, and
/// refuses a target that nobody knows as `staleElement`, which tells an agent to look again. Rated
/// safe, the action reaches the true answer: there is no backend. None can act on the rating.
struct NothingCanAct: RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
}
