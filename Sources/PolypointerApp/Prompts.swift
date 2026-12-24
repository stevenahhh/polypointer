import MCPHost
import OverlayUI
import SeatCore
import Synchronization

/// Carries questions to the prompts of the overlay. The engine needs its gate before the overlay
/// exists, because the overlay needs the engine; until `connect` every answer is no.
final class Prompts: ConfirmationGate, LaunchPrompt {
    private let center = Mutex<PromptCenter?>(nil)
    /// How long the server waits for the answer to a connection.
    private let connectionLimit: Duration

    init(connectionLimit: Duration) { self.connectionLimit = connectionLimit }

    func connect(to center: PromptCenter) { self.center.withLock { $0 = center } }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        await center.withLock { $0 }?.ask(request) ?? .denied
    }

    func ask(_ request: LaunchRequest) async -> LaunchAnswer {
        guard let center = center.withLock({ $0 }) else { return .unanswered }
        return switch await center.askToConnect(ConnectingApp(request.app), within: connectionLimit) {
        case .approved: .approved
        case .denied: .denied
        case .unanswered: .unanswered
        case .onHold: .onHold
        }
    }
}

extension ConnectingApp {
    init(_ app: LaunchingApp) {
        let signer: ProgramSigner = switch app.identity {
        case .apple(let identifier): .apple(identifier: identifier)
        case .team(let identifier, let team): .team(identifier: identifier, team: team)
        case .program: .unproven
        }
        self.init(signer: signer, claimedName: app.claimedName, path: app.path)
    }
}
