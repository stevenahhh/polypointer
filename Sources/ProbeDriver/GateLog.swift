import CryptoKit
import Foundation

/// Writes the JSONL log format that scripts/check-gates recomputes verdicts from
/// (specified in Gates/README.md). Every gate writes trials through `trial`, which applies the
/// one validity rule: a trial is invalid only when a precondition checked before it acted
/// failed or interference attributed to another process was recorded. check-gates recomputes
/// the same rule from the logged facts and rejects any log that disagrees.
struct GateLog {
    enum Interference {
        case otherProcessActivation(pid: pid_t)

        var json: [String: Any] {
            switch self {
            case .otherProcessActivation(let pid): ["kind": "otherProcessActivation", "pid": Int(pid)]
            }
        }
    }

    let handle: FileHandle
    let runID = UUID().uuidString

    func meta(gate: String, settings: [String: Any], batch: Int = 1) {
        write([
            "type": "meta",
            "gate": gate,
            "osBuild": Self.osBuild,
            "build": Self.build,
            "settings": settings,
            "batch": batch,
            "runId": runID,
        ])
    }

    @discardableResult
    func trial(
        sub: String, index: Int, preconditions: [String: Bool], interference: [Interference] = [],
        pass: Bool, metrics: [String: Double], variant: String? = nil, detail: [String: Any] = [:]
    ) -> Bool {
        precondition(!preconditions.isEmpty, "a trial must record the preconditions it checked before acting")
        let valid = preconditions.values.allSatisfy { $0 } && interference.isEmpty
        var line: [String: Any] = [
            "type": "trial", "sub": sub, "index": index, "t": Date().timeIntervalSince1970,
            "preconditions": preconditions, "interference": interference.map(\.json),
            "valid": valid, "pass": valid && pass, "metrics": metrics,
        ]
        if let variant { line["variant"] = variant }
        if !detail.isEmpty { line["detail"] = detail }
        write(line)
        return valid
    }

    func note(_ text: String, detail: [String: Any] = [:]) {
        var line: [String: Any] = ["type": "note", "text": text]
        if !detail.isEmpty { line["detail"] = detail }
        write(line)
    }

    func write(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        handle.write(data + Data([0x0A]))
    }

    static let osBuild: String = {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    /// First 16 hex digits of the SHA-256 of this executable: batches are summed only
    /// when they share it.
    static let build: String = {
        guard let path = Bundle.main.executablePath, let data = FileManager.default.contents(atPath: path) else {
            return "unknown"
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }()
}
