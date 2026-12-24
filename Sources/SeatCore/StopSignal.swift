import Synchronization

/// Tells once that a permit became void. It never goes back. Asking and raising take no lock under which
/// anybody else's code runs.
public final class StopSignal: Sendable {
    private struct State {
        var next: UInt64 = 0
        var waiting: [UInt64: @Sendable () -> Void] = [:]
    }

    private let raised = Atomic(false)
    private let state = Mutex(State())

    public init() {}

    public var isRaised: Bool { raised.load(ordering: .acquiring) }

    public func raise() { for tell in raiseSilently() { tell() } }

    /// Leaves the telling to the caller, who can raise several signals before anybody is told.
    public func raiseSilently() -> [@Sendable () -> Void] {
        state.withLock { state in
            raised.store(true, ordering: .releasing)
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
    }

    fileprivate func add(_ tell: @escaping @Sendable () -> Void) -> UInt64 {
        state.withLock { state in
            state.next += 1
            state.waiting[state.next] = tell
            return state.next
        }
    }

    /// False when `raise` has taken it already.
    fileprivate func remove(_ id: UInt64) -> Bool {
        // Let go of only after the lock: it can hold the last reference to another watch, which then comes here.
        let tell = state.withLock { $0.waiting.removeValue(forKey: id) }
        return tell != nil
    }
}

/// Keep it as long as you want to be told. A call that runs already may still finish after `end`.
public final class StopWatch: Sendable {
    private let signal: StopSignal
    private let id: UInt64

    init(_ signal: StopSignal, _ tell: @escaping @Sendable () -> Void) {
        self.signal = signal
        id = signal.add(tell)
    }

    deinit { end() }

    public func end() { _ = withdraw() }

    /// False when it was told, is being told or has ended.
    func withdraw() -> Bool { signal.remove(id) }
}
