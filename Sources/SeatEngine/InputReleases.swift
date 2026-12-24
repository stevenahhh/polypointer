import SeatCore
import Synchronization

struct ReleaseKey: Hashable {
    let seat: SeatID
    let kind: BackendKind
}

/// The only caller of `InputBackend.releaseAll`. A backend releases a seat once at a time, also when the
/// last resort of a process that ends asks while the engine does: the later call joins the running one.
/// The permits of the seat are void before anybody asks, so the running release covers both.
final class InputReleases: Sendable {
    private let running = Mutex<[ReleaseKey: Task<Void, Never>]>([:])

    /// Every release of this seat that has not returned.
    func running(for seat: SeatID) -> [BackendKind: Task<Void, Never>] {
        running.withLock { running in
            Dictionary(uniqueKeysWithValues: running.filter { $0.key.seat == seat }.map { ($0.key.kind, $0.value) })
        }
    }

    /// The release cannot be cancelled by whoever waits for it.
    func release(_ seat: SeatID, by backend: any InputBackend) -> Task<Void, Never> {
        let key = ReleaseKey(seat: seat, kind: backend.kind)
        return running.withLock { running in
            if let task = running[key] { return task }
            let task = Task.detached { [self] in
                await backend.releaseAll(seat: seat)
                self.running.withLock { $0[key] = nil }
            }
            running[key] = task
            return task
        }
    }
}
