import AppKit
@preconcurrency import ScreenCaptureKit

/// Screenshots that show only windows of ProbeDriver and ProbeTarget, never anything of the person.
@MainActor
enum OverlayShots {
    /// `area` is what the image shows, global with the origin at the top left. Nil when that is not certain.
    struct Shot {
        let display: CGRect
        let image: CGImage
        let area: CGRect?
    }

    /// One image per display, saved as PNG in the log directory. Empty when macOS refuses.
    static func take(_ name: String, target: pid_t?, log: GateLog) async -> [Shot] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
        let own = content.applications.filter { $0.processID == getpid() || $0.processID == target }
        let windows = content.windows.filter { window in window.isOnScreen && own.contains { $0.processID == window.owningApplication?.processID } }
        let filled = windows.filter { $0.owningApplication?.processID == target && $0.windowLayer == 0 }.map(\.frame)
        var shots: [Shot] = []
        for (index, display) in content.displays.enumerated() {
            let filter = SCContentFilter(display: display, including: own, exceptingWindows: [])
            let settings = SCStreamConfiguration()
            settings.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            settings.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            settings.showsCursor = false
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: settings) else { continue }
            let file = "overlay-\(name)-display\(index + 1)"
            if !save(image, file) { log.note("\(file).png is not of this run: it was there already, or could not be written") }
            let origin = origin(of: image, display: display.frame, windows: windows.map(\.frame), filled: filled)
            log.note("picture", detail: [
                "name": file, "begins": origin.map { [$0.x, $0.y] } ?? "not certain",
                "windows": windows.map { [$0.frame.minX, $0.frame.minY, $0.frame.width, $0.frame.height] },
            ])
            shots.append(Shot(display: display.frame, image: image, area: origin.map { CGRect(origin: $0, size: display.frame.size) }))
        }
        return shots
    }

    /// False when a picture of that name was there already. That one stays.
    @discardableResult
    static func save(
        _ image: CGImage, _ name: String, in directory: String? = ProcessInfo.processInfo.environment["POLY_LOG_DIR"]
    ) -> Bool {
        guard let directory, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        guard Run.create(png, at: "\(directory)/\(name).png") else {
            Run.say("\(name).png is not of this run: it was there already, or could not be written. Use a new log directory")
            return false
        }
        return true
    }

    /// Where a picture of single apps begins. Measured on macOS 27.3: at the upper left corner of the captured windows
    /// and not of the display. No header says so, so every corner of a window or of the display is tried. The right one
    /// puts all opaque pixels into `windows` and fills those in `filled`. Nil unless exactly one does.
    static func origin(of image: CGImage, display: CGRect, windows: [CGRect], filled: [CGRect]) -> CGPoint? {
        guard let pixels = pixels(image) else { return nil }
        let scale = CGFloat(image.width) / display.width, step = 8
        let shown = windows.map { $0.intersection(display) }.filter { !$0.isEmpty }, solid = filled.map { $0.intersection(display) }.filter { !$0.isEmpty }
        guard !solid.isEmpty else { return nil }
        var opaque: [CGPoint] = []
        for y in stride(from: 0, to: image.height, by: step) {
            for x in stride(from: 0, to: image.width, by: step) where pixels[(y * image.width + x) * 4 + 3] > 200 {
                opaque.append(CGPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale))
            }
        }
        func isOpaque(_ point: CGPoint) -> Bool {
            let x = Int(point.x * scale), y = Int(point.y * scale)
            return x >= 0 && y >= 0 && x < image.width && y < image.height && pixels[(y * image.width + x) * 4 + 3] > 200
        }
        func fits(_ origin: CGPoint) -> Bool {
            // The corners of a window are round.
            let isFilled = solid.allSatisfy { frame in
                let inner = frame.insetBy(dx: 16, dy: 16)
                return stride(from: 0, through: 1, by: 0.125).allSatisfy { x in
                    stride(from: 0, through: 1, by: 0.125).allSatisfy { y in
                        isOpaque(CGPoint(x: inner.minX + inner.width * x - origin.x, y: inner.minY + inner.height * y - origin.y))
                    }
                }
            }
            return isFilled && opaque.allSatisfy { point in
                shown.contains { $0.insetBy(dx: -1, dy: -1).contains(CGPoint(x: point.x + origin.x, y: point.y + origin.y)) }
            }
        }
        let lefts = Set(shown.map(\.minX) + [display.minX]), tops = Set(shown.map(\.minY) + [display.minY])
        let fitting = lefts.flatMap { x in tops.map { CGPoint(x: x, y: $0) } }.filter(fits)
        return fitting.count == 1 ? fitting[0] : nil
    }

    private static func pixels(_ image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return isDrawn ? pixels : nil
    }

    /// Whether a drawn cursor is in `rect`. `display` is the area that the image shows, in the same coordinates: a strong color and white text or
    /// outline, each on a noticeable part of it.
    static func showsCursor(in image: CGImage, display: CGRect, rect: CGRect) -> Bool {
        let share = ink(in: image, display: display, rect: rect)
        return share.strong > 0.1 && share.white > 0.03
    }

    static func ink(in image: CGImage, display: CGRect, rect: CGRect) -> (strong: Double, white: Double) {
        let scale = CGFloat(image.width) / display.width
        let area = CGRect(
            x: (rect.minX - display.minX) * scale, y: (rect.minY - display.minY) * scale, width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard let part = image.cropping(to: area), let pixels = pixels(part), !pixels.isEmpty else { return (0, 0) }
        var strong = 0, white = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let color = pixels[offset..<(offset + 3)]
            guard pixels[offset + 3] > 200, let low = color.min(), let high = color.max() else { continue }
            if high - low > 60 { strong += 1 } else if low > 230 { white += 1 }
        }
        let count = Double(pixels.count / 4)
        return (Double(strong) / count, Double(white) / count)
    }
}
