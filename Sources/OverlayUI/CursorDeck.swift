import CoreGraphics
import SeatCore

@MainActor
protocol CursorSurface: AnyObject {
    var style: CursorStyle { get set }
    /// `fades` when the person does not want to see things move.
    func show(at tip: CGPoint, placement: CursorPlacement, fades: Bool)
    func hide()
    func close()
}

/// A source of display frames that runs only between `start` and `stop`.
@MainActor
protocol FrameTicker: AnyObject {
    var isRunning: Bool { get }
    func start(on display: CGDirectDisplayID, onFrame: @escaping @MainActor (Double) -> Void)
    func stop()
}

struct CursorStyle: Equatable, Sendable {
    /// What the person sees of the agent's work.
    enum State: Sendable { case idle, acting, waiting, stopped }

    let slot: Int
    let name: String
    var state = State.idle
}

/// Positions of all seat cursors. Frames are requested only while at least one cursor glides.
@MainActor
final class CursorDeck {
    private struct Cursor {
        var style: CursorStyle
        var tagWidth: CGFloat
        let surface: any CursorSurface
        /// Nil while the cursor is hidden.
        var tip: CGPoint?
        var destination: CGPoint?
        var placement: CursorPlacement?
        var motion: CursorMotion?

        mutating func forgetPlace() {
            (tip, destination, placement, motion) = (nil, nil, nil, nil)
        }
    }

    private let displays: @MainActor () -> [Display]
    private let ticker: any FrameTicker
    private let reduceMotion: @MainActor () -> Bool
    private let measure: @MainActor (CursorStyle) -> CGFloat
    private let makeSurface: @MainActor (CursorStyle) -> any CursorSurface
    private var cursors: [SeatID: Cursor] = [:]

    init(
        ticker: any FrameTicker,
        displays: @escaping @MainActor () -> [Display],
        reduceMotion: @escaping @MainActor () -> Bool,
        measure: @escaping @MainActor (CursorStyle) -> CGFloat,
        makeSurface: @escaping @MainActor (CursorStyle) -> any CursorSurface
    ) {
        self.ticker = ticker
        self.displays = displays
        self.reduceMotion = reduceMotion
        self.measure = measure
        self.makeSurface = makeSurface
    }

    /// Shows the seat's cursor at `point`, or hides it when the seat has no place.
    func place(_ seat: SeatID, style: CursorStyle, at point: CGPoint?) {
        var cursor = cursors[seat] ?? make(style)
        if cursor.style != style {
            cursor.style = style
            cursor.surface.style = style
            let width = measure(style)
            // The old place of the tag was chosen for its old width.
            if width != cursor.tagWidth { (cursor.tagWidth, cursor.destination) = (width, nil) }
        }
        guard let point, let place = Displays.locate(point, in: displays()) else {
            cursor.surface.hide()
            cursor.forgetPlace()
            cursors[seat] = cursor
            stopIfStill()
            return
        }
        if cursor.destination == place.point {
            cursors[seat] = cursor
            return
        }

        let placement = CursorPlacement.choose(
            at: place.point, tagWidth: cursor.tagWidth, on: place.display.frame, avoiding: occupiedTags(except: seat)
        )
        let fades = reduceMotion() && cursor.tip.map { $0 != place.point } == true
        cursor.destination = place.point
        cursor.placement = placement
        if let from = cursor.tip, from != place.point, !reduceMotion() {
            cursor.motion = CursorMotion(from: from, to: place.point)
        } else {
            cursor.motion = nil
            cursor.tip = place.point
        }
        cursors[seat] = cursor
        cursor.surface.show(at: cursor.tip ?? place.point, placement: placement, fades: fades)
        if cursor.motion != nil, !ticker.isRunning {
            ticker.start(on: place.display.id) { [weak self] time in self?.frame(at: time) }
        }
        stopIfStill()
    }

    func close(_ seat: SeatID) {
        cursors.removeValue(forKey: seat)?.surface.close()
        stopIfStill()
    }

    func closeAll() {
        for seat in Array(cursors.keys) { close(seat) }
    }

    /// Displays were added, removed or rearranged: every glide ends, because its display may be
    /// gone, and every cursor goes straight to where `spot` says it belongs now.
    func displaysChanged(spot: (SeatID) -> CGPoint?) {
        ticker.stop()
        let visible = cursors.filter { $0.value.destination != nil }
        for seat in visible.keys { cursors[seat]?.forgetPlace() }
        for (seat, cursor) in visible.sorted(by: { $0.key.slot < $1.key.slot }) {
            place(seat, style: cursor.style, at: spot(seat) ?? cursor.destination)
        }
    }

    private func frame(at time: Double) {
        for (seat, cursor) in cursors {
            guard var motion = cursor.motion, let placement = cursor.placement else { continue }
            if motion.start == nil { motion.start = time }
            let (tip, finished) = motion.position(at: time)
            cursors[seat]?.tip = tip
            cursors[seat]?.motion = finished ? nil : motion
            cursor.surface.show(at: tip, placement: placement, fades: false)
        }
        stopIfStill()
    }

    private func stopIfStill() {
        if ticker.isRunning, cursors.values.allSatisfy({ $0.motion == nil }) { ticker.stop() }
    }

    private func occupiedTags(except seat: SeatID) -> [CGRect] {
        cursors.compactMap { id, cursor in
            guard id != seat, let placement = cursor.placement, let point = cursor.destination else { return nil }
            return placement.tag.offsetBy(dx: point.x, dy: point.y)
        }
    }

    private func make(_ style: CursorStyle) -> Cursor {
        Cursor(style: style, tagWidth: measure(style), surface: makeSurface(style))
    }
}
