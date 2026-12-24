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
    func unregister(_ combination: KeyCombination)
}

@MainActor
final class StopHotKey {
    enum Status: Equatable, Sendable {
        case off
        case registered(KeyCombination, wanted: KeyCombination)
        case unavailable
    }

    private let registrar: any HotKeyRegistrar
    private var onPress: (@MainActor () -> Void)?
    private(set) var status = Status.off

    init(registrar: any HotKeyRegistrar) { self.registrar = registrar }

    func enable(onPress: @escaping @MainActor () -> Void) {
        disable()
        self.onPress = onPress
        renew()
    }

    /// The system tells neither when a combination becomes free nor whether a registered one still arrives, and
    /// nothing documented answers that. So this does not look: it lets go of the shortcut and registers the best one
    /// that is free now. Presses arrive on the main thread too, so none comes in between.
    func renew() {
        guard let onPress else { return }
        if let registered { registrar.unregister(registered) }
        status = .unavailable
        let candidates = KeyCombination.stopCandidates
        if let free = candidates.first(where: { registrar.register($0, onPress: onPress) }) {
            status = .registered(free, wanted: candidates[0])
        }
    }

    func disable() {
        if let registered { registrar.unregister(registered) }
        onPress = nil
        status = .off
    }

    private var registered: KeyCombination? {
        if case .registered(let combination, _) = status { combination } else { nil }
    }
}

final class SystemHotKeyRegistrar: HotKeyRegistrar {
    private static let signature: OSType = 0x506F_6C79 // "Poly"

    private var hotKeys: [KeyCombination: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private var tracking: CFRunLoopObserver?
    private var onPress: (@MainActor () -> Void)?

    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool {
        guard hotKeys[combination] == nil, !Self.isSystemShortcut(combination), handler != nil || installHandler() else { return false }
        hotKeys[combination] = Self.registerExclusively(combination)
        guard hotKeys[combination] != nil else {
            removeUnusedHandler()
            return false
        }
        self.onPress = onPress
        return true
    }

    func unregister(_ combination: KeyCombination) {
        if let hotKey = hotKeys.removeValue(forKey: combination) { UnregisterEventHotKey(hotKey) }
        removeUnusedHandler()
    }

    private func removeUnusedHandler() {
        guard hotKeys.isEmpty else { return }
        if let handler { RemoveEventHandler(handler) }
        if let tracking { CFRunLoopObserverInvalidate(tracking) }
        (handler, tracking, onPress) = (nil, nil, nil)
    }

    /// Exclusive, so a combination another app holds exclusively is reported and not shared.
    private static func registerExclusively(_ combination: KeyCombination) -> EventHotKeyRef? {
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combination.keyCode, combination.modifiers, EventHotKeyID(signature: signature, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey
        )
        return status == noErr ? hotKey : nil
    }

    private func installHandler() -> Bool {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            // All hot keys of the app stop. Carbon delivers application events on the main thread.
            let registrar = Unmanaged<SystemHotKeyRegistrar>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { registrar.onPress?() }
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return false }
        tracking = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
            MainActor.assumeIsolated { Self.deliverPresses() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), tracking, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        return true
    }

    /// An open menu, also a submenu, fetches the events and leaves a press of the shortcut in the queue until it
    /// closes. A menu item cannot hear it either, because the system makes this event of the key before any menu
    /// sees it. This asks for no other event, so it learns of no other key.
    private static func deliverPresses() {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let queue = GetMainEventQueue()
        while let event = AcquireFirstMatchingEventInQueue(queue, 1, &pressed, OptionBits(kEventQueueOptionsNone)) {
            defer { ReleaseEvent(event) }
            guard RemoveEventFromQueue(queue, event) == noErr else { return }
            SendEventToEventTarget(event, GetEventDispatcherTarget())
        }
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
