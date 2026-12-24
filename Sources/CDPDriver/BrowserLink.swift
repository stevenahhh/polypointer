import CoreGraphics
import SeatCore
import Synchronization

/// A page of the browser and the browser window it is in.
struct PageCandidate: Hashable, Sendable {
    let target: String
    let title: String
    let url: String
    /// The browser's own number, which is not the one of the window server.
    let browserWindow: Int
    let bounds: CGRect
}

/// One running browser. Every page gets its own connection, so a page that floods or breaks its
/// connection reaches no other page; one more connection lists the pages.
final class BrowserLink: Sendable {
    private struct State {
        var control: CDPConnection?
        /// The control connection's session of each page.
        var sessions: [String: String] = [:]
    }

    let pid: Int32
    let endpoint: BrowserEndpoint
    /// The person's own Chrome, attached with their consent. This app never closes it.
    let isPersons: Bool
    let clock: any EngineClock
    private let opener: any CDPSocketOpening
    private let state = Mutex(State())
    /// The fields of each page that were passwords once, by the browser's own numbers. These outlive a
    /// connection, and with it the reader that saw the password.
    private let secrets = Mutex<[String: (loader: String, nodes: Set<Int>)]>([:])
    private let exited = Atomic<Bool>(false)

    init(pid: Int32, endpoint: BrowserEndpoint, isPersons: Bool, opener: any CDPSocketOpening, clock: any EngineClock) {
        self.pid = pid
        self.endpoint = endpoint
        self.isPersons = isPersons
        self.opener = opener
        self.clock = clock
    }

    func connect(until deadline: Moment) async throws(CDPFailure) -> CDPConnection {
        let connection = CDPConnection(clock: clock)
        connection.start(on: try await opener.open(endpoint, pid: pid, until: deadline) { connection.receive($0) })
        return connection
    }

    static func attach(_ target: String, on connection: CDPConnection, until deadline: Moment) async throws(CDPFailure) -> String {
        let answer = try await connection.call(
            "Target.attachToTarget", ["targetId": .string(target), "flatten": true], until: deadline
        )
        guard let session = answer["sessionId"]?.string else { throw .failed }
        return session
    }

    /// The connection for the browser itself, opened again after it was lost.
    func control(until deadline: Moment) async throws(CDPFailure) -> CDPConnection {
        if let control = state.withLock({ $0.control }), control.isOpen { return control }
        let fresh = try await connect(until: deadline)
        let (current, spare) = state.withLock { state -> (CDPConnection, CDPConnection?) in
            if let control = state.control, control.isOpen { return (control, fresh) }
            state.control = fresh
            state.sessions = [:]
            return (fresh, nil)
        }
        spare?.close()
        return current
    }

    func pages(until deadline: Moment) async throws(CDPFailure) -> [PageCandidate] {
        let control = try await control(until: deadline)
        let listed = try await control.call("Target.getTargets", until: deadline)["targetInfos"]?.array ?? []
        // A prerendered page is of type page too, but no window shows it.
        let pages = listed.filter { $0["type"]?.string == "page" && $0["subtype"] == nil }
        let present = Set(pages.compactMap { $0["targetId"]?.string })
        state.withLock { state in state.sessions = state.sessions.filter { present.contains($0.key) } }
        secrets.withLock { secrets in secrets = secrets.filter { present.contains($0.key) } }
        var found: [PageCandidate] = []
        for page in pages {
            guard let target = page["targetId"]?.string else { continue }
            do {
                let session = try await session(of: target, on: control, until: deadline)
                let (window, bounds) = try await Self.window(of: session, on: control, until: deadline)
                found.append(PageCandidate(
                    target: target, title: page["title"]?.string ?? "", url: page["url"]?.string ?? "",
                    browserWindow: window, bounds: bounds
                ))
            } catch CDPFailure.noAnswer {
                throw CDPFailure.noAnswer
            } catch {
                // This page closed while it was asked. The others still count.
                guard control.isOpen else { throw error }
                state.withLock { $0.sessions[target] = nil }
            }
        }
        return found
    }

    private func session(of target: String, on control: CDPConnection, until deadline: Moment) async throws(CDPFailure) -> String {
        if let known = state.withLock({ $0.sessions[target] }), control.isLive(known) { return known }
        let session = try await Self.attach(target, on: control, until: deadline)
        state.withLock { if $0.control === control { $0.sessions[target] = session } }
        return session
    }

    /// Asks through a session, never by target identifier: Chrome 156 stops answering every client
    /// when it is asked for the window of an identifier that no longer exists.
    static func window(
        of session: String, on connection: CDPConnection, until deadline: Moment
    ) async throws(CDPFailure) -> (window: Int, bounds: CGRect) {
        let answer = try await connection.call("Browser.getWindowForTarget", session: session, until: deadline)
        guard let window = answer["windowId"]?.int, let bounds = answer["bounds"],
              let left = bounds["left"]?.number, let top = bounds["top"]?.number,
              let width = bounds["width"]?.number, let height = bounds["height"]?.number
        else { throw .failed }
        return (window, CGRect(x: left, y: top, width: width, height: height))
    }

    func secrets(of target: String, loader: String) -> Set<Int> {
        secrets.withLock { secrets in secrets[target].flatMap { $0.loader == loader ? $0.nodes : nil } ?? [] }
    }

    func keepSecrets(_ nodes: Set<Int>, of target: String, loader: String) {
        secrets.withLock { secrets in
            let known = secrets[target].flatMap { $0.loader == loader ? $0.nodes : nil } ?? []
            secrets[target] = (loader, known.union(nodes))
        }
    }

    /// Whether the browser process is known to have ended.
    var hasExited: Bool { exited.load(ordering: .acquiring) }

    func markExited() { exited.store(true, ordering: .releasing) }

    func disconnect() {
        state.withLock { state in
            defer { state = State() }
            return state.control
        }?.close()
    }
}
