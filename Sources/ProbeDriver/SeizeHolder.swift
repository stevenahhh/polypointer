import AppKit
import MCPHost

/// What the child is told over its socket.
struct HoldOrder: Codable {
    let seize: String
    let keep: String
    let moved: [UInt64]
    let once: Bool
    var isSimulated = false

    /// Opens nothing; for the self-check.
    static let simulated = HoldOrder(seize: "", keep: "", moved: [], once: false, isSimulated: true)
}

/// Events in order, for one reader.
@MainActor
final class Inbox<Event: Sendable> {
    private var waiting: [Event] = []
    private var reader: CheckedContinuation<Event?, Never>?
    private var generation = 0

    func send(_ event: Event) {
        guard let reader else { return waiting.append(event) }
        self.reader = nil
        reader.resume(returning: event)
    }

    /// Nil when nothing arrives in time.
    func next(within seconds: Double) async -> Event? {
        if !waiting.isEmpty { return waiting.removeFirst() }
        generation += 1
        let current = generation
        return await withCheckedContinuation { continuation in
            reader = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated {
                    guard current == self.generation, let reader = self.reader else { return }
                    self.reader = nil
                    reader.resume(returning: nil)
                }
            }
        }
    }
}

/// The child process that holds the device; see `SeizeGate.hold`.
@MainActor
final class SeizeHolder {
    /// `refused` is the answer of macOS; `notOpened` means that it was not asked.
    /// `gaveUp`: the child gave the device back on its own.
    enum Event: Equatable, Sendable { case seized, refused(String), notOpened(String), moved(Int), removed, gaveUp(String), ended }

    private(set) var exited = false
    private var child: OwnChild?
    /// The parent's end of the socket. The kernel closes it when this process dies.
    private var link: Int32 = -1
    private let output = Pipe()
    private let events = Inbox<Event>()
    private let exits = Inbox<Void>()
    private var pending = Data()
    private var source: (any DispatchSourceRead)?

    /// Nil also when the person cannot see the page.
    init?(_ order: HoldOrder, log: GateLog?) {
        var ends: [Int32] = [-1, -1]
        guard order.isSimulated || SeizeGate.guide.isOnScreen && !Run.attended,
              let data = try? JSONEncoder().encode(order), socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0
        else { return nil }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        link = ends[0]
        defer { close(ends[1]) }
        let source = DispatchSource.makeReadSource(fileDescriptor: output.fileHandleForReading.fileDescriptor, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { _ = self?.read() } }
        source.resume()
        self.source = source
        child = try? OwnChild.start(
            ["seize-gate", "--hold"], input: ends[1], output: output.fileHandleForWriting.fileDescriptor
        ) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish() } }
        }
        try? output.fileHandleForWriting.close()
        guard let child else {
            source.cancel()
            close(link)
            return nil
        }
        let own = dup(link)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = OwnParent.give(data, over: own)
            close(own)
        }
        log?.process(child.pid, role: .app)
        Run.atExit { self.forceEnd() }
    }

    func next(within seconds: Double) async -> Event? { await events.next(within: seconds) }

    /// Asks the child to give the device back and exit.
    func letGo() { shutdown(link, SHUT_RDWR) }

    func forceEnd() {
        if !exited { child?.forceEnd() }
    }

    /// Gives the device back, if need be by force.
    func end() async {
        letGo()
        if await !hasExited(within: 5) { await dismiss() }
    }

    /// Without this, a child that answers too late would still take the mouse.
    func dismiss() async {
        forceEnd()
        _ = await hasExited(within: 5)
    }

    func hasExited(within seconds: Double) async -> Bool {
        if !exited { _ = await exits.next(within: seconds) }
        return exited
    }

    @discardableResult
    private func read() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
        guard n > 0 else {
            source?.cancel()
            return false
        }
        pending.append(contentsOf: buffer[0..<n])
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            guard let fields = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            switch fields["ev"] as? String {
            case "seized": events.send(.seized)
            case "refused": events.send(.refused(fields["why"] as? String ?? ""))
            case "notOpened": events.send(.notOpened(fields["why"] as? String ?? ""))
            case "moved": events.send(.moved(fields["by"] as? Int ?? 0))
            case "removed": events.send(.removed)
            case "gaveUp": events.send(.gaveUp(fields["why"] as? String ?? ""))
            default: break
            }
        }
        return true
    }

    /// The child is gone, so reading what it still said ends.
    private func finish() {
        while read() {}
        exited = true
        close(link)
        link = -1
        events.send(.ended)
        exits.send(())
    }
}
