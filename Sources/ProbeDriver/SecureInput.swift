import AppKit
import Carbon

/// Secure event input hides the keys of the person from every tap.
enum SecureInput {
    static var isOn: Bool { IsSecureEventInputEnabled() }

    /// The process that macOS names as the holder.
    static var holder: pid_t? {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }

    static var holderDescription: String {
        guard let pid = holder else { return "macOS does not say which process holds it" }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, UInt32(name.count))
        let text = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return "process \(pid)\(text.isEmpty ? "" : " (\(text))") holds it"
    }
}
