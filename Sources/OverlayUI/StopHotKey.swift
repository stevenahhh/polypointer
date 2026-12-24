import AppKit
import Carbon.HIToolbox

struct KeyCombination: Hashable, Sendable {
    let keyCode: UInt32
    /// Carbon modifier flags.
    let modifiers: UInt32
    let symbols: String
    /// The same key as `NSMenuItem.keyEquivalent` names it.
    let menuKey: String

    /// Keys that have the same position and meaning on every layout, so what the menu shows is
    /// what the human presses. The first free one is used.
    static let stopCandidates = [
        KeyCombination(keyCode: UInt32(kVK_Escape), modifiers: UInt32(controlKey | optionKey | cmdKey), symbols: "\u{2303}\u{2325}\u{2318}\u{238B}", menuKey: "\u{1B}"),
        KeyCombination(keyCode: UInt32(kVK_Delete), modifiers: UInt32(controlKey | optionKey | cmdKey), symbols: "\u{2303}\u{2325}\u{2318}\u{232B}", menuKey: "\u{8}"),
        KeyCombination(keyCode: UInt32(kVK_Escape), modifiers: UInt32(controlKey | shiftKey | cmdKey), symbols: "\u{2303}\u{21E7}\u{2318}\u{238B}", menuKey: "\u{1B}"),
    ]

    var menuModifiers: NSEvent.ModifierFlags {
        let pairs = [(controlKey, NSEvent.ModifierFlags.control), (optionKey, .option), (shiftKey, .shift), (cmdKey, .command)]
        return pairs.reduce(into: []) { flags, pair in
            if modifiers & UInt32(pair.0) != 0 { flags.insert(pair.1) }
        }
    }
}

/// Registers one global shortcut with the system. It needs no permission, because the system
/// reports only that one combination.
@MainActor
protocol HotKeyRegistrar: AnyObject {
    /// False when the combination is taken or the system refuses it.
    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool
    func unregister()
}

@MainActor
final class StopHotKey {
    enum Status: Equatable, Sendable {
        case off
        case registered(KeyCombination, wanted: KeyCombination)
        case unavailable
    }

    private let registrar: any HotKeyRegistrar
    private(set) var status = Status.off

    init(registrar: any HotKeyRegistrar) { self.registrar = registrar }

    func enable(onPress: @escaping @MainActor () -> Void) {
        disable()
        status = .unavailable
        let candidates = KeyCombination.stopCandidates
        for candidate in candidates where registrar.register(candidate, onPress: onPress) {
            status = .registered(candidate, wanted: candidates[0])
            return
        }
    }

    func disable() {
        registrar.unregister()
        status = .off
    }
}

final class SystemHotKeyRegistrar: HotKeyRegistrar {
    private static let signature: OSType = 0x506F_6C79 // "Poly"

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var onPress: (@MainActor () -> Void)?

    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool {
        unregister()
        guard !Self.isSystemShortcut(combination), installHandler() else { return false }
        // Exclusive, so a combination another app holds exclusively is reported and not shared.
        let status = RegisterEventHotKey(
            combination.keyCode, combination.modifiers, EventHotKeyID(signature: Self.signature, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey
        )
        guard status == noErr, hotKey != nil else {
            unregister()
            return false
        }
        self.onPress = onPress
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        onPress = nil
    }

    private func installHandler() -> Bool {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            // This is the app's only hot key. Carbon delivers application events on the main thread.
            let registrar = Unmanaged<SystemHotKeyRegistrar>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { registrar.onPress?() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        return status == noErr
    }

    /// Whether an enabled shortcut from System Settings uses the combination.
    private static func isSystemShortcut(_ combination: KeyCombination) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return keys.contains { key in
            key[kHISymbolicHotKeyEnabled as String] as? Bool == true
                && (key[kHISymbolicHotKeyCode as String] as? NSNumber)?.uint32Value == combination.keyCode
                && (key[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.uint32Value == combination.modifiers
        }
    }
}
