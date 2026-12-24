import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
@testable import CaptureDriver

let timeout = Duration.seconds(5)

/// Fires when its last owner lets go of it.
private final class Lifetime: Sendable {
    private let ended: Signal

    init(_ ended: Signal) { self.ended = ended }
    deinit { ended.fire() }
}

struct Rig: Sendable {
    let desk: Desk
    let clock: FakeClock
    let capture: WindowCapture

    init(_ desk: Desk = Desk(), clock: FakeClock = FakeClock(), ownPID: Int32 = 1) {
        self.desk = desk
        self.clock = clock
        capture = WindowCapture(screen: desk, lookup: desk, clock: clock, timeout: timeout, ownPID: ownPID,
            encode: { [desk] in desk.encode($0) })
    }

    /// `ended` fires once the capture's own work is over, also when the caller got its answer earlier.
    func start(
        _ window: WindowRef = Desk.window, by seat: SeatID? = nil, ended: Signal = Signal()
    ) -> Task<Result<CapturedImage, CaptureError>, Never> {
        Task { [desk, capture] in
            do throws(CaptureError) {
                let life = Lifetime(ended)
                return .success(try await capture.capture(window, by: seat) { [life] in
                    _ = life
                    return await desk.isLeased()
                })
            } catch {
                return .failure(error)
            }
        }
    }

    func result(_ window: WindowRef = Desk.window, by seat: SeatID? = nil) async throws -> Result<CapturedImage, CaptureError> {
        let task = start(window, by: seat)
        return try await within { await task.value }
    }

    func error(_ window: WindowRef = Desk.window) async throws -> CaptureError? { try await result(window).error }
}

extension Result {
    var error: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
