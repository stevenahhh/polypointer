import ApplicationServices
import Darwin
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import Synchronization
import Testing
@testable import CaptureDriver
@testable import MCPHost
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

/// Pauses of up to 0.6 s end at once. Longer ones are limits, which pass only when a test says so.
final class TestClock: EngineClock {
    private struct Sleeper {
        let length: Duration
        let wake: AsyncStream<Void>.Continuation
    }

    private let sleepers = Mutex<[UUID: Sleeper]>([:])
    private let real = SystemEngineClock()

    var now: Moment { real.now }

    func sleep(until deadline: Moment) async throws {
        let length = deadline.sinceOrigin - now.sinceOrigin
        try Task.checkCancellation()
        guard length > .milliseconds(600) else { return }
        let (woken, wake) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        sleepers.withLock { $0[id] = Sleeper(length: length, wake: wake) }
        for await _ in woken { break }
        sleepers.withLock { $0[id] = nil }
        try Task.checkCancellation()
    }

    var isIdle: Bool { sleepers.withLock { $0.isEmpty } }

    /// Ends every running limit of at most `length`.
    func expire(upTo length: Duration) {
        for sleeper in sleepers.withLock({ $0.values.filter { $0.length <= length } }) { sleeper.wake.yield() }
    }
}

/// The waits of the thread that ends the process. None passes by itself.
final class FakeWaits: Sendable {
    private let state = Mutex<(running: [(Duration, DispatchSemaphore)], over: [Duration])>(([], []))

    func wait(for signal: DispatchSemaphore, _ limit: Duration) -> Bool {
        let isOver = state.withLock { state in
            if let place = state.over.firstIndex(of: limit) {
                state.over.remove(at: place)
                return true
            }
            state.running.append((limit, signal))
            return false
        }
        if isOver { return false }
        signal.wait()
        // Whoever ended the limit took the entry.
        return state.withLock { state in
            guard let place = state.running.firstIndex(where: { $0.1 === signal }) else { return false }
            state.running.remove(at: place)
            return true
        }
    }

    /// Ends one wait of this length, the running one or else the next.
    func expire(_ limit: Duration) {
        state.withLock { state in
            guard let place = state.running.firstIndex(where: { $0.0 == limit }) else { return state.over.append(limit) }
            state.running.remove(at: place).1.signal()
        }
    }
}

final class FakeWindowServer: WindowServer {
    private let state = Mutex<(listed: [WindowInfo], next: [WindowInfo]?)>(([], nil))

    func windows() -> [WindowInfo]? {
        state.withLock { state in
            defer { if let next = state.next { state = (next, nil) } }
            return state.listed
        }
    }

    func set(_ windows: [WindowInfo]) { state.withLock { $0 = (windows, nil) } }

    /// The windows change right after the next list was taken.
    func setAfterNextListing(_ windows: [WindowInfo]) { state.withLock { $0.next = windows } }
}

final class FakeAccessibility: AccessibilitySystem {
    private final class Observation: AXObservation {}

    private struct State {
        var windows: [Int32: [AXWindow]] = [:]
        var closeHandlers: [AXWindow: @Sendable () -> Void] = [:]
        var tabs: [AXElement: [AXTab]] = [:]
        /// What an element of a window that was shown once answers, whichever Space is shown.
        var answering: [AXElement: AXWindow] = [:]
    }

    private let state = Mutex(State())

    func show(_ windows: [AXWindow], pid: Int32) {
        state.withLock { state in
            state.windows[pid] = windows
            for window in windows { state.answering[window.element] = window }
        }
    }
    func isWatching(_ window: AXWindow) -> Bool { state.withLock { $0.closeHandlers[window] != nil } }
    func destroy(_ window: AXWindow) { state.withLock { $0.closeHandlers.removeValue(forKey: window) }?() }

    func windows(pid: Int32) throws -> [AXWindow] { state.withLock { $0.windows[pid] ?? [] } }
    func window(of element: AXElement, pid: Int32) throws -> AXWindow {
        guard let window = state.withLock({ $0.answering[element] }) else { throw AXFailure(code: -1) }
        return window
    }
    func focusedWindow(pid: Int32) throws -> AXWindow? { state.withLock { $0.windows[pid]?.first } }
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool { false }
    func setTabs(_ tabs: [AXTab], of window: AXWindow) { state.withLock { $0.tabs[window.element] = tabs } }
    func tabBars(of window: AXWindow) throws -> [[AXTab]] { state.withLock { $0.tabs[window.element] }.map { [$0] } ?? [] }
    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { Observation() }
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation { Observation() }
    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation { Observation() }
    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        state.withLock { $0.closeHandlers[window] = onClose }
        return Observation()
    }
}

/// A screen that may not be recorded.
struct ForbiddenScreen: CaptureSystem {
    func isPermitted() -> Bool { false }
    func windows(_ done: @escaping @Sendable (Result<[any ShareableWindow], CaptureError>) -> Void) {
        done(.failure(.permissionMissing))
    }
}

final class FakePeers: PeerVerifying {
    private let app: Mutex<LaunchingApp>

    init(_ identity: LaunchIdentity) { app = Mutex(Self.app(identity)) }

    func next(_ identity: LaunchIdentity) { app.withLock { $0 = Self.app(identity) } }
    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp { app.withLock { $0 } }

    static func app(_ identity: LaunchIdentity) -> LaunchingApp {
        LaunchingApp(claimedName: "Agent", path: "/Applications/Agent.app", identity: identity)
    }
}

/// Clicks every element it is asked to.
final class FakeBackend: InputBackend {
    let kind = BackendKind.accessibility
    private let state = Mutex<[WindowRef]>([])
    private let disturbances: Set<Disturbance>
    private let onRelease: @Sendable () async -> Void

    init(disturbances: Set<Disturbance> = [], onRelease: @escaping @Sendable () async -> Void = {}) {
        self.disturbances = disturbances
        self.onRelease = onRelease
    }

    var performed: [WindowRef] { state.withLock { $0 } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer(disturbances: disturbances) }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize(texts: .compared)
        let window = permit.window
        state.withLock { $0.append(window) }
        return Delivery(proof: .verified(Observation("pressed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async { await onRelease() }
}

/// Knows one element, a button, in every window.
struct FakeReader: WindowReader {
    var label = "Delete"
    var surroundings = Shared(Surroundings.none)

    func reads(_ window: WindowRef) -> Bool { true }
    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) {
        ([ObservedElement(ref: ElementRef(token: "e1"), role: "button", label: label, value: nil, frame: nil)], nil)
    }
    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation { Observation("holds") }
    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        .known(TargetFacts(identity: "e1", role: "button", label: label, surroundings: surroundings.value, alsoActs: []))
    }
}

/// Knows one button whose click needs no prompt, or one that nothing tells apart from others.
struct HarmlessReader: WindowReader {
    /// Instead of what is known about the button.
    var answer: TargetAnswer?
    var asked = Shared(0)

    func reads(_ window: WindowRef) -> Bool { true }
    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) { ([], nil) }
    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation { Observation("holds") }
    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        asked.set(asked.value + 1)
        return answer ?? .known(TargetFacts(
            identity: "e1", role: "AXButton", roleOrigin: .native, label: "Search",
            visibleText: "Search", inItem: false, isSecure: false, isDefaultButton: false, submitsForm: false, form: .none,
            alsoActs: []
        ))
    }
}

@MainActor
final class FakeRegistrar: HotKeyRegistrar {
    private var onPress: (@MainActor () -> Void)?
    private(set) var registrations = 0
    var isRegistered: Bool { onPress != nil }
    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool {
        self.onPress = onPress
        registrations += 1
        return true
    }
    func unregister(_ combination: KeyCombination) { onPress = nil }
    func press() { onPress?() }
}

@MainActor
final class FakePermissionAccess: PermissionAccess {
    private(set) var requests: [OverlayUI.Permission] = []
    /// All that no feature needs beyond what the app always needs is missing.
    func isGranted(_ permission: OverlayUI.Permission) -> Bool { permission != .inputMonitoring }
    func request(_ permission: OverlayUI.Permission) { requests.append(permission) }
    func openSettings(_ permission: OverlayUI.Permission) {}
}

@MainActor
final class FakeTicker: FrameTicker {
    let isRunning = false
    func start(on display: CGDirectDisplayID, onFrame: @escaping @MainActor (Double) -> Void) {}
    func stop() {}
}

@MainActor
final class FakeCursorSurface: CursorSurface {
    var style = CursorStyle(slot: 0, name: "")
    func show(at tip: CGPoint, placement: CursorPlacement, fades: Bool) {}
    func hide() {}
    func close() {}
}

@MainActor
final class FakePromptSurface: PromptSurface {
    private(set) var current: (id: UInt64, subject: PromptSubject)?
    func show(_ subject: PromptSubject, id: UInt64) { current = (id, subject) }
    func update(_ state: PromptState) {}
    func hide() { current = nil }
}

/// An MCP client on the app's socket. Every read has a limit of 20 s.
final class Agent: Sendable {
    private let descriptor: Int32
    private let pending = Mutex(Data())
    private let nextID = Mutex(0)

    init(path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var on: Int32 = 1, limit = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(result == 0)
    }

    deinit { close(descriptor) }

    /// Nil when the connection was accepted, otherwise why it was refused.
    func initialize() async throws -> String? {
        let answer = try await request("initialize", [
            "protocolVersion": "2025-11-25", "capabilities": [String: String](), "clientInfo": ["name": "t", "version": "1"],
        ])
        return (answer["error"] as? [String: Any])?["message"] as? String
    }

    func call(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
        let answer = try await request("tools/call", ["name": tool, "arguments": arguments])
        return try #require((answer["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
    }

    struct Receipt: Sendable {
        let outcome: String?
        let reason: String?
    }

    func click() async throws -> Receipt {
        let answer = try await call("click", ["target": ["element": "e1"]])
        return Receipt(outcome: answer["outcome"] as? String, reason: answer["reason"] as? String)
    }

    func leave() { shutdown(descriptor, SHUT_WR) }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        let id = nextID.withLock { id in
            id += 1
            return id
        }
        let message = ["jsonrpc": "2.0", "id": id, "method": method, "params": params] as [String: Any]
        let line = try JSONSerialization.data(withJSONObject: message) + [0x0A]
        let answer = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [self] in
                _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                continuation.resume(returning: readAnswer(to: id))
            }
        }
        let data = try #require(answer)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The answer with this id, or the refusal of the whole connection, which has none.
    private func readAnswer(to id: Int) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            while let line = nextLine() {
                let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                if object?["id"] as? Int == id || object?["id"] is NSNull { return line }
            }
            let count = read(descriptor, &chunk, chunk.count)
            guard count > 0 else { return nil }
            pending.withLock { $0.append(contentsOf: chunk[..<count]) }
        }
    }

    private func nextLine() -> Data? {
        pending.withLock { data in
            guard let end = data.firstIndex(of: 0x0A) else { return nil }
            defer { data = Data(data[(end + 1)...]) }
            return Data(data[data.startIndex..<end])
        }
    }
}
