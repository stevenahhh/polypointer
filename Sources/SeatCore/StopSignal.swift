import Synchronization

/// Says that a permit became void. It never goes back. Asking and raising take no lock.
public final class StopSignal: Sendable {
    private let raised = Atomic(false)

    public init() {}

    public var isRaised: Bool { raised.load(ordering: .acquiring) }

    public func raise() { raised.store(true, ordering: .releasing) }
}
