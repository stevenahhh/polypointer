import Darwin
import Foundation

/// The line to scripts/agent-test, which starts this process and the agents: a socket in the private directory of the
/// run, one JSON object in each line. Only the process that started this one is listened to.
@MainActor
final class RunnerLink {
    enum Order: Hashable, Sendable {
        /// An agent that has not taken its first step yet.
        case agent(pid_t)
        case judge
        case end

        init?(_ line: Data) {
            guard let fields = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
            switch fields["cmd"] as? String {
            case "agent":
                guard let pid = (fields["pid"] as? Int).flatMap({ pid_t(exactly: $0) }) else { return nil }
                self = .agent(pid)
            case "judge": self = .judge
            case "end": self = .end
            default: return nil
            }
        }
    }

    let runner: pid_t
    /// Ends when the runner closes its side.
    let orders: AsyncStream<Order>
    private let descriptor: Int32

    /// Nil unless scripts/agent-test started this process.
    init?() {
        guard let directory = Run.runDirectory,
              let runner = ProcessInfo.processInfo.environment["POLY_RUNNER_PID"].flatMap({ pid_t($0) }),
              let descriptor = Self.connect(to: directory + "/agents.sock")
        else { return nil }
        guard Self.peer(of: descriptor) == runner else {
            close(descriptor)
            return nil
        }
        self.runner = runner
        self.descriptor = descriptor
        let (orders, found) = AsyncStream.makeStream(of: Order.self)
        self.orders = orders
        Thread.detachNewThread {
            var pending = Data(), buffer = [UInt8](repeating: 0, count: 1 << 12)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                pending.append(contentsOf: buffer[..<count])
                while let end = pending.firstIndex(of: 0x0A) {
                    if let order = Order(pending[pending.startIndex..<end]) { found.yield(order) }
                    pending.removeSubrange(pending.startIndex...end)
                }
            }
            found.finish()
        }
    }

    func tell(_ event: String, _ fields: [String: Any] = [:]) {
        Run.write(fields.merging(["ev": event]) { $1 }, to: descriptor)
    }

    private static func connect(to path: String) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    private static func peer(of descriptor: Int32) -> pid_t? {
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 ? pid : nil
    }
}
