import Darwin
import Foundation

/// Where one browser listens for this user: a port of the loopback interface and a secret path.
struct BrowserEndpoint: Hashable, Sendable {
    static let fileName = "DevToolsActivePort"

    let port: UInt16
    let path: String

    var url: URL { URL(string: "ws://127.0.0.1:\(port)\(path)")! }

    /// Reads what Chrome writes into its profile: the port and the path, one per line. Nil unless
    /// it is exactly that, for example while Chrome is still writing it.
    init?(activePortFile data: Data) {
        guard data.count <= 256, let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 2, let port = UInt16(lines[0]), port > 0,
              lines[1].wholeMatch(of: /\/devtools\/browser\/[0-9A-Fa-f-]{36}/) != nil
        else { return nil }
        self.port = port
        path = String(lines[1])
    }

    static func read(profile: URL) -> BrowserEndpoint? {
        guard let file = try? FileHandle(forReadingFrom: profile.appending(path: fileName)) else { return nil }
        defer { try? file.close() }
        return (try? file.read(upToCount: 257)).flatMap(BrowserEndpoint.init(activePortFile:))
    }

    /// Whether this very process listens on the port, and only on the loopback address. The file
    /// stays behind when a browser crashes, and then any other program may get its port.
    func isServed(by pid: Int32) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        // Room for files that are opened between the two calls.
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 64)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.stride))
        guard used > 0 else { return false }
        return files.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride).contains { file in
            guard file.proc_fdtype == PROX_FDTYPE_SOCKET else { return false }
            var info = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, length) == length,
                  info.psi.soi_kind == SOCKINFO_TCP
            else { return false }
            let tcp = info.psi.soi_proto.pri_tcp
            let local = tcp.tcpsi_ini
            return tcp.tcpsi_state == TSI_S_LISTEN
                && UInt16(bigEndian: UInt16(truncatingIfNeeded: local.insi_lport)) == port
                && Int32(local.insi_vflag) & INI_IPV4 != 0
                && local.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian
        }
    }
}
