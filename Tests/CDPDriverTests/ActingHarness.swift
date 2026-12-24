@_spi(PermitMint) import SeatCore
import Synchronization
@testable import CDPDriver

let drag = Intent.drag(from: Fixture.point, to: Fixture.farPoint, kind: .html5)

/// A permit whose answer the test decides for every event, counted from 1.
final class FakeValidity: PermitValidity {
    private let state = Mutex<(epoch: UInt64, events: Int)>((0, 0))
    private let rule: @Sendable (Int) -> ActionError?

    let stopSignal = StopSignal()

    init(_ rule: @escaping @Sendable (Int) -> ActionError? = { _ in nil }) { self.rule = rule }

    var currentEpoch: UInt64 { state.withLock { $0.epoch } }
    var events: Int { state.withLock { $0.events } }

    func stop() { state.withLock { $0.epoch += 1 } }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        if let refusal { throw refusal }
        let number = state.withLock { state in
            state.events += 1
            return state.events
        }
        if let error = rule(number) { throw error }
    }
}

extension Harness {
    func perform(
        _ intent: Intent, seat: SeatID = Fixture.seat, validity: FakeValidity = FakeValidity(),
        textsMustBeUnchanged: Bool = false
    ) async throws -> Result<Delivery, ActionError> {
        try await within { [driver, clock] in
            let permit = ActionPermit(
                seat: seat, window: Fixture.window, guardPlan: .verifyOnly, epoch: 0, deadline: clock.now + .seconds(10),
                textsMustBeUnchanged: textsMustBeUnchanged, validity: validity
            )
            do throws(ActionError) {
                return .success(try await driver.perform(intent, permit: permit))
            } catch {
                return .failure(error)
            }
        }
    }

    /// From the first command that `matches` on, time passes whenever somebody waits for it, until
    /// `body` is done. A single step could come before the wait it is meant for.
    func letTimePass<T>(
        after matches: @escaping @Sendable (FakeBrowser.Command) -> Bool, _ body: () async throws -> T
    ) async throws -> T {
        let started = Signal()
        browser.after { if matches($0) { started.fire() } }
        let running = Task { [clock] in
            await started.wait()
            while !Task.isCancelled {
                await clock.waitForSleeper(dueWithin: .seconds(1000))
                clock.advance(by: .seconds(1))
                await Task.yield()
            }
        }
        defer {
            running.cancel()
            started.fire()
        }
        return try await body()
    }

    func release(_ seat: SeatID = Fixture.seat) async throws {
        try await within { [driver] in await driver.releaseAll(seat: seat) }
    }
}

extension Result where Success == Delivery, Failure == ActionError {
    var isVerified: Bool { if case .success(let delivery) = self, case .verified = delivery.proof { true } else { false } }
    var isUnverified: Bool { if case .success(let delivery) = self, case .unverified = delivery.proof { true } else { false } }
    var error: ActionError? { if case .failure(let error) = self { error } else { nil } }
    var isUncertain: Bool { if case .dispatchedUnverified = error { true } else { isUnverified } }

    /// Everything the receipt would say about it.
    var text: String {
        switch self {
        case .success(let delivery):
            switch delivery.proof {
            case .verified(let seen), .unverified(let seen): seen.summary
            }
        case .failure(let error): "\(error)"
        }
    }
}
