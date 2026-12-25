import CoreGraphics
import SeatCore

/// Where the page is in its window. The protocol does not say it, so it is derived, and only when
/// the page fills the width of the window: a side panel would make it a guess.
struct PageLayout: Hashable, Sendable {
    /// Window points per CSS pixel.
    let zoom: Double
    let top: Double
    let width: Double
    let height: Double

    static func read(
        _ page: PageSession, _ document: PageDocument, frame: CGRect?, until deadline: Moment
    ) async throws(CDPFailure) -> PageLayout? {
        let viewport = try await page.call("Page.getLayoutMetrics", until: deadline)["cssVisualViewport"]
        let size = try await page.read("size", in: document, until: deadline)
        guard let frame, let zoom = viewport?["zoom"]?.number, let width = size["width"]?.number, let height = size["height"]?.number
        else { return nil }
        return PageLayout(window: frame.size, zoom: zoom, pinch: viewport?["scale"]?.number ?? 0, width: width, height: height)
    }

    init?(window: CGSize, zoom: Double, pinch: Double, width: Double, height: Double) {
        let top = window.height - height * zoom
        guard zoom > 0, pinch == 1, abs(window.width - width * zoom) < 2, top > -2 else { return nil }
        self.zoom = zoom
        self.top = max(top, 0)
        self.width = width
        self.height = height
    }

    /// Nil outside of the page.
    func pagePoint(_ point: WindowPoint) -> (x: Double, y: Double)? {
        let x = point.x / zoom, y = (point.y - top) / zoom
        return x >= 0 && y >= 0 && x < width && y < height ? (x, y) : nil
    }

    func windowRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * zoom, y: rect.minY * zoom + top, width: rect.width * zoom, height: rect.height * zoom)
    }
}
