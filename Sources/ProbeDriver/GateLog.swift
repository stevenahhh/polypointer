import CryptoKit
import Foundation

/// Writes the JSONL log format that scripts/check-gates recomputes verdicts from.
/// The format is specified in Gates/README.md.
struct GateLog {
    let handle: FileHandle

    func meta(gate: String, settings: [String: Any], batch: Int = 1) {
        write([
            "type": "meta",
            "gate": gate,
            "osBuild": Self.osBuild,
            "build": Self.build,
            "settings": settings,
            "batch": batch,
        ])
    }

    func trial(
        sub: String, index: Int, valid: Bool, pass: Bool, metrics: [String: Double],
        reason: String? = nil, detail: [String: Any] = [:]
    ) {
        var line: [String: Any] = [
            "type": "trial", "sub": sub, "index": index, "valid": valid, "pass": pass, "metrics": metrics,
        ]
        if let reason { line["reason"] = reason }
        if !detail.isEmpty { line["detail"] = detail }
        write(line)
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
