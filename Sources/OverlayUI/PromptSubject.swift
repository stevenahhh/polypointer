import SeatCore

/// Who signed a program, as the caller verified on its running code.
public enum ProgramSigner: Hashable, Sendable {
    /// Part of macOS. Apple chose the identifier.
    case apple(identifier: String)
    /// A developer team that Apple issued a certificate to. The team chose the identifier, which can
    /// be that of a program of somebody else.
    case team(identifier: String, team: String)
    /// Nobody known. Every other build is another program.
    case unproven
}

/// A program that wants to connect agents, as found from its process.
public struct ConnectingApp: Hashable, Sendable {
    public let signer: ProgramSigner
    /// What the program calls itself. Anyone can choose any name.
    public let claimedName: String?
    public let path: String?

    public init(signer: ProgramSigner, claimedName: String?, path: String?) {
        self.signer = signer
        self.claimedName = claimedName
        self.path = path
    }
}

public enum PromptAnswer: Hashable, Sendable {
    case approved
    /// A click on "Don't Allow" that `HardwareInputPolicy` accepted.
    case denied
    /// Nobody answered: timeout, cancellation, "stop all", or shutdown.
    /// Treat it as a denial, but do not remember it as the human's decision.
    case unanswered
    /// The human was not asked: this program or others asked recently, or too many questions are
    /// open. Do not remember it either.
    case onHold
}

enum PromptSubject: Hashable, Sendable {
    case action(ConfirmationRequest)
    case newApp(ConnectingApp)
    /// With the reason why the agents were stopped.
    case resume(after: StopCause?)
    /// Whether agents may click there again.
    case pausedApp(PausedApp)

    /// Each kind has its own places in the queue, so connecting apps cannot crowd out seats.
    enum Kind: Hashable { case action, newApp, resume, pausedApp }

    var kind: Kind {
        switch self {
        case .action: .action
        case .newApp: .newApp
        case .resume: .resume
        case .pausedApp: .pausedApp
        }
    }
}

enum PromptChoice: Hashable, Sendable { case approve, deny }
