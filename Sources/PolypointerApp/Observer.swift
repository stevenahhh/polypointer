import CaptureDriver
import MCPHost
import SeatCore
import SeatEngine

/// Reads leased windows: elements through the drivers, pictures through the capture.
struct Observer: WindowObserving {
    let drivers: Drivers
    let capture: WindowCapture
    let host: SeatHost

    func observe(_ window: WindowRef, includeImage: Bool) async throws(PerceptionError) -> WindowObservation {
        let read = try await drivers.reader(of: window)?.elements(of: window)
        guard includeImage else {
            guard let read else { throw .noElements }
            return WindowObservation(elements: read.all, image: nil, blockedBy: read.blockedBy)
        }
        guard let seat = await host.snapshot().seats.first(where: { $0.lease == window })?.id else { throw .windowGone }
        let image: CapturedImage
        do throws(CaptureError) {
            image = try await capture.capture(window, by: seat) { [host] in
                await host.snapshot().seats.contains { $0.lease == window }
            }
        } catch {
            throw PerceptionError(error)
        }
        return WindowObservation(
            elements: read?.all, image: ObservedImage(data: image.data, mimeType: image.mimeType, scale: image.scale),
            blockedBy: read?.blockedBy
        )
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        guard let reader = drivers.reader(of: window) else { throw .noElements }
        return try await reader.waitFor(condition, in: window)
    }
}

extension PerceptionError {
    init(_ error: CaptureError) {
        self = switch error {
        case .permissionMissing: .permissionMissing
        case .leaseLost: .windowGone
        case .notOnScreen: .windowNotVisible
        case .borderEmpty: .notCapturable
        case .usedUp: .picturesUsedUp
        case .geometryUncertain, .busy, .overloaded, .deadline, .cancelled, .unavailable: .notReadable
        }
    }
}
