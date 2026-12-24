import Foundation
import SeatCore

/// Rates an intent before it runs; agent-declared risk is applied on top and can only raise it.
public protocol RiskClassifier: Sendable {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskLevel
}

/// The default classifier: only hover and scroll are known safe; everything else is
/// unclassified, which the default gate denies.
public struct IntentRiskClassifier: RiskClassifier {
    public init() {}

    public func classify(_ intent: Intent, context: OfferContext) async -> RiskLevel {
        switch intent.kind {
        case .hover, .scroll: .safe
        case .click, .typeText, .pressKey, .pointerDrag, .html5Drag: .unclassified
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

    func denies(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(bundleIdentifiers.contains) ?? false
    }
}
