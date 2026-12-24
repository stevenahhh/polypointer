import CoreGraphics
import SeatCore
@testable import OverlayUI

@MainActor
final class FakeDirectory: SeatDirectory {
    var names: [SeatID: String] = [:]
    var windows: [WindowRef: WindowDescription] = [
        Fixture.window: WindowDescription(appName: "Editor", title: "Notes", frame: CGRect(x: 100, y: 100, width: 400, height: 300)),
    ]
    var elements: [ElementRef: WindowPoint] = [:]
    var stack = WindowStack.unknown

    func name(of seat: SeatID) -> String? { names[seat] }
    func describe(_ window: WindowRef) -> WindowDescription? { windows[window] }
    func location(of element: ElementRef, in window: WindowRef) -> WindowPoint? { elements[element] }
    func windowsInView() -> WindowStack { stack }
}

/// The human works in no window at all.
struct NoFocus: HumanFocusSource {
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { HumanFocusLog(.noKeyWindow(frontApp: nil)).trail(since: mark) }
}

@MainActor
final class FakeRegistrar: HotKeyRegistrar {
    var taken: Set<KeyCombination> = []
    private(set) var registered: KeyCombination?
    private var onPress: (@MainActor () -> Void)?

    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool {
        guard !taken.contains(combination) else { return false }
        registered = combination
        self.onPress = onPress
        return true
    }

    func unregister() {
        registered = nil
        onPress = nil
    }

    func press() { onPress?() }
}

@MainActor
final class FakePermissionAccess: PermissionAccess {
    var granted: Set<Permission> = []
    private(set) var requests: [Permission] = []
    private(set) var settings: [Permission] = []

    func isGranted(_ permission: Permission) -> Bool { granted.contains(permission) }
    func request(_ permission: Permission) { requests.append(permission) }
    func openSettings(_ permission: Permission) { settings.append(permission) }
}
