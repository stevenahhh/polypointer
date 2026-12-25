import Foundation
import SeatCore

/// Rates an intent before it runs; agent-declared risk is applied on top and can only raise it.
public protocol RiskClassifier: Sendable {
    /// Resolves the target and rates it. The engine calls this again before every permit, so
    /// also after every approval: a different or missing identity and other or unreadable
    /// surroundings void it (`approvalVoid`); a higher level or a new label needs a new approval. An
    /// action that needs an approval is refused without a prompt while the identity
    /// (`staleElement`) or the surroundings (`surroundingsUnknown`) are unknown.
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment
    /// The same for the case that `backend` performs the action, or any backend when it is nil. A
    /// rating without a backend is never lower than the one for any single backend: the engine does
    /// not look again when it is safe. A rating for one backend never lets another one act.
    func classify(_ intent: Intent, context: OfferContext, by backend: BackendKind?) async -> RiskAssessment
}

public extension RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext, by backend: BackendKind?) async -> RiskAssessment {
        await classify(intent, context: context)
    }
}

public struct RiskAssessment: Hashable, Sendable {
    public let level: RiskLevel
    /// The resolved target as shown in the confirmation prompt (for example role and label).
    public let label: String?
    /// The names of everything the action sets off, the target first, when that is more than the target.
    public let names: [String]
    /// A stable identity of the resolved target (for example element reference, role and frame),
    /// so two targets with the same level and label are never taken for one. Nil when unknown.
    public let identity: String?
    /// The texts around the target, shown in the prompt too.
    public let surroundings: Surroundings
    /// The driver could not prove which control the action reaches.
    public let isNotProven: Bool
    /// `label` has no name of the target, only the key for example.
    public let isUnnamed: Bool
    /// Its word saves something, so the texts around it count even when nobody is asked.
    public let saves: Bool
    /// Why the action must not run, whoever would approve it.
    public let refusal: Refusal?
    /// The site of the page the target is in, if it is in one.
    public let site: String?
    /// Stands for this one load of that page.
    public let pageLoad: String?
    /// It only follows a link on `site`. The person is asked once for each load of the page.
    public let followsLink: Bool

    public init(
        level: RiskLevel, label: String? = nil, names: [String] = [], identity: String? = nil, surroundings: Surroundings = .unknown,
        isNotProven: Bool = false, isUnnamed: Bool = false, saves: Bool = false, refusal: Refusal? = nil,
        site: String? = nil, pageLoad: String? = nil, followsLink: Bool = false
    ) {
        self.level = level
        self.label = label
        self.names = names
        self.identity = identity
        self.surroundings = surroundings
        self.isNotProven = isNotProven
        self.isUnnamed = isUnnamed
        self.saves = saves
        self.refusal = refusal
        self.site = site
        self.pageLoad = pageLoad
        self.followsLink = followsLink
    }
}

/// The default classifier: only hover and scroll are known safe; everything else is
/// unclassified. It resolves no target identity, so the engine refuses those without a prompt.
public struct IntentRiskClassifier: RiskClassifier {
    public init() {}

    public func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        switch intent.kind {
        case .hover, .scroll: RiskAssessment(level: .safe)
        case .click, .typeText, .pressKey, .pointerDrag, .html5Drag: RiskAssessment(level: .unclassified)
        }
    }
}

/// Denies every request: risky, unclassified and pointer takeover alike.
public struct DenyingConfirmationGate: ConfirmationGate {
    public init() {}

    public func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer { .denied }
}

/// Allows only actions that disturb nothing of the human's.
public struct VerifyOnlyGuardPolicy: GuardPolicy {
    public init() {}

    public func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        offer.disturbances.isEmpty ? .verifyOnly : nil
    }
}

/// The bundled list of apps whose windows can never be leased. Agents cannot change it.
public struct LeaseDenyList: Sendable {
    let bundleIdentifiers: Set<String>

    init(bundleIdentifiers: Set<String>) { self.bundleIdentifiers = bundleIdentifiers }

    public static func bundled() throws -> LeaseDenyList {
        struct File: Decodable { let bundleIdentifiers: [String] }
        guard let url = Bundle.module.url(forResource: "lease-deny-list", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        return LeaseDenyList(bundleIdentifiers: Set(file.bundleIdentifiers))
    }

    /// Whether windows of this app can never be leased. An app without a bundle identifier cannot be
    /// checked against the list, so it is denied too. The engine decides leases with this same check.
    public func denies(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(bundleIdentifiers.contains) ?? true
    }
}
