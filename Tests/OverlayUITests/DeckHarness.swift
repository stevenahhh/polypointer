import CoreGraphics
import SeatCore
@testable import OverlayUI

@MainActor
final class FakeTicker: FrameTicker {
    private(set) var starts: [CGDirectDisplayID] = []
    private var onFrame: (@MainActor (Double) -> Void)?

    var isRunning: Bool { onFrame != nil }

    func start(on display: CGDirectDisplayID, onFrame: @escaping @MainActor (Double) -> Void) {
        starts.append(display)
        self.onFrame = onFrame
    }

    func stop() { onFrame = nil }

    func tick(_ time: Double) { onFrame?(time) }
}

@MainActor
final class FakeCursorSurface: CursorSurface {
    var style: CursorStyle
    private(set) var fades = 0
    private(set) var tip: CGPoint?
    private(set) var placement: CursorPlacement?
    private(set) var isClosed = false

    init(style: CursorStyle) { self.style = style }

    var tag: CGRect? {
        guard let tip, let placement else { return nil }
        return placement.tag.offsetBy(dx: tip.x, dy: tip.y)
    }

    func show(at tip: CGPoint, placement: CursorPlacement, fades: Bool) {
        if fades { self.fades += 1 }
        self.tip = tip
        self.placement = placement
    }

    func hide() { tip = nil }
    func close() { isClosed = true }
}

@MainActor
final class DeckHarness {
    let ticker = FakeTicker()
    var displays = [Fixture.display]
    var reduceMotion = false
    private(set) var surfaces: [FakeCursorSurface] = []
    private(set) var deck: CursorDeck!

    init(measure: @escaping @MainActor (CursorStyle) -> CGFloat = { _ in 60 }) {
        deck = CursorDeck(
            ticker: ticker, displays: { [unowned self] in displays }, reduceMotion: { [unowned self] in reduceMotion },
            measure: measure,
            makeSurface: { [unowned self] style in
                let surface = FakeCursorSurface(style: style)
                surfaces.append(surface)
                return surface
            }
        )
    }

    func surface(slot: Int) -> FakeCursorSurface? { surfaces.last { $0.style.slot == slot && !$0.isClosed } }

    func place(_ seat: SeatID, at point: CGPoint?) {
        deck.place(seat, style: CursorStyle(slot: seat.slot, name: "Agent"), at: point)
    }
}
