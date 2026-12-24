import AppKit

/// Says when VoiceOver turns on. Told by the system, so nothing runs in between.
@MainActor
final class VoiceOverWatch {
    var onTurnedOn: (@MainActor () -> Void)?
    private var isOn: Bool
    private var observation: NSKeyValueObservation?

    init(isOn: Bool) { self.isOn = isOn }

    static func system() -> VoiceOverWatch {
        let watch = VoiceOverWatch(isOn: NSWorkspace.shared.isVoiceOverEnabled)
        watch.observation = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak watch] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { watch?.changed(to: NSWorkspace.shared.isVoiceOverEnabled) }
            }
        }
        return watch
    }

    /// The system may report the same state twice.
    func changed(to isOn: Bool) {
        let wasOn = self.isOn
        self.isOn = isOn
        if isOn, !wasOn { onTurnedOn?() }
    }
}
