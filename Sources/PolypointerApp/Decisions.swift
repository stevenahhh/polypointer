import MCPHost
import OverlayUI

/// Carries what the person decided about apps from the server to the menu, and what the person takes back to the
/// server.
@MainActor
final class Decisions {
    private var server: SeatServer?
    private var latest: [LaunchDecision] = []

    /// Until the server stops.
    func follow(_ server: SeatServer, on overlay: SeatOverlay) {
        self.server = server
        Task { [weak overlay] in
            for await decisions in server.decisions {
                latest = decisions
                overlay?.answeredApps = Self.rows(decisions)
            }
        }
    }

    func takeBack(_ answered: AnsweredApp) {
        let identities = latest.filter { ConnectingApp($0.app) == answered.app }.map(\.app.identity)
        Task { [server] in
            for identity in identities {
                if answered.isAllowed { await server?.deny(identity) } else { await server?.forget(identity) }
            }
        }
    }

    /// Builds that nobody signed look the same to the person, so they share a row.
    private static func rows(_ decisions: [LaunchDecision]) -> [AnsweredApp] {
        var rows: [AnsweredApp] = []
        for decision in decisions {
            let app = ConnectingApp(decision.app)
            if let place = rows.firstIndex(where: { $0.app == app }) {
                rows[place] = AnsweredApp(app: app, isAllowed: rows[place].isAllowed || decision.isAllowed)
            } else {
                rows.append(AnsweredApp(app: app, isAllowed: decision.isAllowed))
            }
        }
        return rows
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
