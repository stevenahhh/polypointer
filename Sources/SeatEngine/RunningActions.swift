import SeatCore
import Synchronization

/// The actions that run, for whoever ends them without waiting for the engine, which may be stuck.
final class RunningActions: Sendable {
    private struct Entry {
        let seat: SeatID
        let window: WindowRef
        let validity: ActionValidity
    }

    private let entries = Mutex<[ObjectIdentifier: Entry]>([:])

    func add(_ validity: ActionValidity, seat: SeatID, window: WindowRef) {
        entries.withLock { $0[ObjectIdentifier(validity)] = Entry(seat: seat, window: window, validity: validity) }
    }

    func remove(_ validity: ActionValidity) { entries.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(validity)) } }

    var isEmpty: Bool { entries.withLock { $0.isEmpty } }

    func endAll(for cause: StopCause) { end(for: cause) { _ in true } }
    func end(of seat: SeatID, for cause: StopCause) { end(for: cause) { $0.seat == seat } }
    func end(in window: WindowRef, for cause: StopCause) { end(for: cause) { $0.window == window } }

    /// Every permit is void before anybody is told.
    private func end(for cause: StopCause, _ ends: (Entry) -> Bool) {
        let ended = entries.withLock { $0.values.filter(ends) }
        let told = ended.flatMap { $0.validity.end(for: cause) }
        for tell in told { tell() }
    }
}
