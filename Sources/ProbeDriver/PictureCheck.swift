import CoreGraphics
import Foundation
import ImageIO

struct Color: Equatable, Sendable {
    let red, green, blue: Int

    init(_ red: Int, _ green: Int, _ blue: Int) { (self.red, self.green, self.blue) = (red, green, blue) }

    init?(hex: String) {
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return nil }
        self.init(value >> 16, value >> 8 & 0xFF, value & 0xFF)
    }

    var hex: String { [red, green, blue].map { ($0 < 16 ? "0" : "") + String($0, radix: 16, uppercase: true) }.joined() }

    /// Whether the parts that are full in `other` stand out from those that are empty, however dark both are.
    func hasHue(of other: Color) -> Bool {
        let parts = [(red, other.red), (green, other.green), (blue, other.blue)]
        guard let low = parts.filter({ $0.1 == 255 }).map(\.0).min(), let high = parts.filter({ $0.1 == 0 }).map(\.0).max()
        else { return false }
        return low - high > 24
    }

    func isNear(_ other: Color, _ tolerance: Int) -> Bool {
        abs(red - other.red) <= tolerance && abs(green - other.green) <= tolerance && abs(blue - other.blue) <= tolerance
    }
}

/// A marker of ProbeTarget; its center is a point of the window.
struct Marker: Sendable {
    let center: CGPoint
    let side: Double
    let color: Color
}

/// Finds the markers in a picture of a window of ProbeTarget, and anything that does not belong there.
/// The picture stays in memory.
enum PictureCheck {
    struct Reading: Sendable {
        /// For every marker how far it is from its place, in window points; nil when it was not found.
        let distances: [Double?]
        /// Pixels in a color that belongs to something else, such as the covering window.
        var forbidden: Int { strangers.reduce(0) { $0 + $1.count } }
        /// Where they are, for each such color that was found.
        let strangers: [Stranger]
        /// The color in the middle of every marker's place.
        let centers: [Color]
        /// Pixels inside the content that are neither background nor marker: a sheet, a menu, a cursor.
        let foreign: Int
        /// The most common color inside the content.
        let background: Color
        /// Those of the foreign pixels that are not a marker in the wrong place either. Nothing that the window
        /// draws explains them.
        let alien: Int
        /// The box around the foreign pixels, from the top left in pixels.
        let foreignBox: (left: Int, top: Int, right: Int, bottom: Int)?
        /// The foreign pixels, one entry for all that lie together.
        let things: [Thing]

        /// The pixels of the cursor: all that is foreign, if it is one thing at `spot`, in points of the window. Else 0.
        func cursor(at spot: CGPoint) -> Int { things.count == 1 && things[0].isAt(spot) ? things[0].count : 0 }
    }

    /// Foreign pixels in squares of the window that touch each other. A gap of 4 points or more divides two things.
    struct Thing: Sendable {
        static let side = 2.0
        var count = 0
        var squares: [SIMD2<Int>] = []

        static func square(_ x: Double, _ y: Double) -> SIMD2<Int> { SIMD2(Int((x / side).rounded(.down)), Int((y / side).rounded(.down))) }

        /// Within 8 points.
        func isAt(_ spot: CGPoint) -> Bool {
            let at = Self.square(spot.x, spot.y)
            return squares.contains { abs($0.x - at.x) <= 4 && abs($0.y - at.y) <= 4 }
        }

        static func all(in counts: [SIMD2<Int>: Int]) -> [Thing] {
            var left = counts, things: [Thing] = []
            while let first = left.popFirst() {
                var thing = Thing(), next = [first]
                while let (square, count) = next.popLast() {
                    thing.count += count
                    thing.squares.append(square)
                    for dx in -1...1 {
                        for dy in -1...1 {
                            let beside = SIMD2(square.x + dx, square.y + dy)
                            if let count = left.removeValue(forKey: beside) { next.append((key: beside, value: count)) }
                        }
                    }
                }
                things.append(thing)
            }
            return things
        }
    }

    /// Pixels near one forbidden color: how many, the box around them from the top left in pixels, and their
    /// mean color. This says what they are without a picture.
    struct Stranger: Sendable {
        let near: Color
        var count = 0
        var box = (left: Int.max, top: Int.max, right: 0, bottom: 0)
        var sum = (0, 0, 0)

        mutating func add(_ color: Color, _ x: Int, _ y: Int) {
            count += 1
            box = (min(box.left, x), min(box.top, y), max(box.right, x), max(box.bottom, y))
            sum = (sum.0 + color.red, sum.1 + color.green, sum.2 + color.blue)
        }

        var json: [String: Any] {
            ["near": near.hex, "count": count, "box": [box.left, box.top, box.right, box.bottom],
             "mean": Color(sum.0 / count, sum.1 / count, sum.2 / count).hex]
        }
    }

    static let forbiddenTolerance = 60
    /// A parent of a sheet can be dimmed, so the tolerance is wide. Colors of markers and of other
    /// windows differ from each other by 128 or more in some part.
    private static let tolerance = 100
    private static let reach = 36.0

    /// `isDimmed`: the window may be darker than any tolerance, so its markers are known by their hue.
    static func read(
        _ png: Data, scale: Double, markers: [Marker], forbidden: [Color], isDimmed: Bool = false
    ) -> Reading? {
        guard let (width, height, bytes) = pixels(of: png) else { return nil }
        return bytes.withUnsafeBufferPointer { pixels in
            func color(_ x: Int, _ y: Int) -> Color {
                let i = (y * width + x) * 4
                return Color(Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            }
            func columns(_ from: Double, _ to: Double) -> Range<Int> { span(from, to, scale, width) }
            func rows(_ from: Double, _ to: Double) -> Range<Int> { span(from, to, scale, height) }

            let distances = markers.map { marker -> Double? in
                var (sumX, sumY, count) = (0.0, 0.0, 0.0)
                for y in rows(marker.center.y - reach, marker.center.y + reach) {
                    for x in columns(marker.center.x - reach, marker.center.x + reach)
                    where isDimmed ? color(x, y).hasHue(of: marker.color) : color(x, y).isNear(marker.color, tolerance) {
                        sumX += Double(x) + 0.5
                        sumY += Double(y) + 0.5
                        count += 1
                    }
                }
                let whole = marker.side * scale * marker.side * scale
                guard count > whole * 0.8, count < whole * 1.25 else { return nil }
                return hypot(sumX / count / scale - marker.center.x, sumY / count / scale - marker.center.y)
            }

            var strangers = forbidden.map { Stranger(near: $0) }
            for y in 0..<height {
                for x in 0..<width {
                    let c = color(x, y)
                    if let index = forbidden.firstIndex(where: { c.isNear($0, forbiddenTolerance) }) { strangers[index].add(c, x, y) }
                }
            }
            strangers.removeAll { $0.count == 0 }
            let centers = markers.map { marker in
                color(min(max(Int(marker.center.x * scale), 0), width - 1), min(max(Int(marker.center.y * scale), 0), height - 1))
            }

            // The markers sit 36 points inside the content. A margin of 24 leaves out the title bar and
            // the rounded corners.
            let xs = markers.map(\.center.x), ys = markers.map(\.center.y)
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else {
                return Reading(distances: distances, strangers: strangers, centers: centers, foreign: 0, background: Color(0, 0, 0), alien: 0, foreignBox: nil, things: [])
            }
            let area = (x: columns(left - 12, right + 12), y: rows(top - 12, bottom + 12))
            var counts: [Int: Int] = [:]
            for y in area.y {
                for x in area.x {
                    let c = color(x, y)
                    counts[(c.red >> 3) << 10 | (c.green >> 3) << 5 | c.blue >> 3, default: 0] += 1
                }
            }
            let common = counts.max { $0.value < $1.value }?.key ?? 0
            let background = Color((common >> 10) << 3 + 4, (common >> 5 & 31) << 3 + 4, (common & 31) << 3 + 4)
            /// A scaled picture mixes a marker with the background at its edges.
            func isOfMarker(_ c: Color) -> Bool {
                markers.contains { marker in
                    stride(from: 0.0, through: 1, by: 0.05).contains { share in
                        func mix(_ a: Int, _ b: Int) -> Int { a + Int(Double(b - a) * share) }
                        return c.isNear(Color(
                            mix(background.red, marker.color.red), mix(background.green, marker.color.green),
                            mix(background.blue, marker.color.blue)), 24)
                    }
                }
            }
            var foreign = 0, alien = 0, box = (left: Int.max, top: Int.max, right: 0, bottom: 0)
            var squares: [SIMD2<Int>: Int] = [:]
            for y in area.y {
                for x in area.x where !color(x, y).isNear(background, 24) {
                    let (px, py) = ((Double(x) + 0.5) / scale, (Double(y) + 0.5) / scale)
                    let isMarker = markers.contains {
                        abs(px - $0.center.x) <= $0.side / 2 + 3 && abs(py - $0.center.y) <= $0.side / 2 + 3
                    }
                    guard !isMarker else { continue }
                    foreign += 1
                    squares[Thing.square(px, py), default: 0] += 1
                    box = (min(box.left, x), min(box.top, y), max(box.right, x), max(box.bottom, y))
                    if !isOfMarker(color(x, y)) { alien += 1 }
                }
            }
            return Reading(distances: distances, strangers: strangers, centers: centers, foreign: foreign, background: background, alien: alien,
                foreignBox: foreign > 0 ? box : nil, things: Thing.all(in: squares))
        }
    }

    private static func pixels(of png: Data) -> (width: Int, height: Int, bytes: [UInt8])? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let (width, height) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        return (width, height, bytes)
    }

    /// The pixels of the whole picture, title bar and edge included, in which it differs from another one of the same
    /// window. Nil when one cannot be read or the sizes differ.
    static func difference(_ png: Data, from normal: Data) -> (count: Int, box: [Int])? {
        guard let one = pixels(of: png), let other = pixels(of: normal), one.width == other.width, one.height == other.height else { return nil }
        var count = 0, box = [Int.max, Int.max, 0, 0]
        for i in stride(from: 0, to: one.bytes.count, by: 4)
        where (i..<i + 4).contains(where: { abs(Int(one.bytes[$0]) - Int(other.bytes[$0])) > 24 }) {
            let (x, y) = (i / 4 % one.width, i / 4 / one.width)
            count += 1
            box = [min(box[0], x), min(box[1], y), max(box[2], x), max(box[3], y)]
        }
        return (count, count > 0 ? box : [])
    }

    private static func span(_ from: Double, _ to: Double, _ scale: Double, _ limit: Int) -> Range<Int> {
        let low = min(max(Int(from * scale), 0), limit)
        return low..<max(low, min(Int(to * scale), limit))
    }

    /// `ProbeDriver capture --self-check`: draws pictures in memory and reads them. It shows nothing and
    /// needs no grant.
    static func selfCheck() -> Bool {
        let size = CGSize(width: 480, height: 400)
        let colors = [Color(255, 0, 0), Color(0, 255, 0), Color(0, 0, 255), Color(255, 255, 0), Color(255, 0, 255)]
        let centers = [(36, 64), (444, 64), (36, 364), (444, 364), (240, 214)]
        let markers = zip(centers, colors).map { Marker(center: CGPoint(x: $0.0, y: $0.1), side: 24, color: $1) }
        let orange = Color(255, 128, 0)

        func drawn(
            _ scale: Double, shift: Double = 0, dim: Double = 1, extra: (CGRect, Color)? = nil, more: [CGRect] = []
        ) -> Data? {
            let (w, h) = (Int(size.width * scale), Int(size.height * scale))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: scale, y: -scale)
            func fill(_ rect: CGRect, _ color: Color) {
                context.setFillColor(red: Double(color.red) / 255 * dim, green: Double(color.green) / 255 * dim,
                                     blue: Double(color.blue) / 255 * dim, alpha: 1)
                context.fill(rect)
            }
            fill(CGRect(origin: .zero, size: size), Color(191, 191, 191))
            for marker in markers {
                fill(CGRect(x: marker.center.x - 12 + shift, y: marker.center.y - 12, width: 24, height: 24), marker.color)
            }
            if let extra { fill(extra.0, extra.1) }
            for rect in more { fill(rect, Color(0, 0, 0)) }
            let data = NSMutableData()
            guard let image = context.makeImage(),
                  let output = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(output, image, nil)
            return CGImageDestinationFinalize(output) ? data as Data : nil
        }
        func picture(_ scale: Double, shift: Double = 0, dim: Double = 1, isDimmed: Bool = false, extra: (CGRect, Color)? = nil) -> Reading? {
            drawn(scale, shift: shift, dim: dim, extra: extra).flatMap {
                read($0, scale: scale, markers: markers, forbidden: [orange], isDimmed: isDimmed)
            }
        }
        /// How many pixels a window over a part of the picture changes, and whether `read` alone misses it.
        func over(_ rect: CGRect) -> (changed: Int?, isMissed: Bool) {
            let window = (rect, Color(40, 60, 90))
            guard let normal = drawn(2), let late = drawn(2, extra: window) else { return (nil, false) }
            return (difference(late, from: normal)?.count, picture(2, extra: window).map { $0.foreign == 0 && $0.forbidden == 0 } ?? false)
        }
        func worst(_ reading: Reading?) -> Double {
            reading.map { $0.distances.map { $0 ?? .infinity }.max() ?? .infinity } ?? .infinity
        }

        /// What counts as the cursor when these are drawn and the pointer is at (130, 150).
        func cursor(_ rects: CGRect...) -> Int? {
            drawn(2, more: rects).flatMap { read($0, scale: 2, markers: markers, forbidden: []) }?.cursor(at: CGPoint(x: 130, y: 150))
        }
        let pointer = CGRect(x: 129, y: 149, width: 10, height: 16)
        let around = cursor(CGRect(x: 116, y: 146, width: 8, height: 8), CGRect(x: 136, y: 146, width: 8, height: 8))
        let farAway = cursor(CGRect(x: 300, y: 300, width: 10, height: 16))
        let checks: [(String, Bool)] = [
            ("scale 1", worst(picture(1)) < 0.1), ("scale 2", worst(picture(2)) < 0.1), ("scale 0.5", worst(picture(0.5)) < 0.6),
            ("clean", picture(2).map { $0.foreign == 0 && $0.forbidden == 0 } ?? false),
            ("a shift of 2 points", (1.8...2.2).contains(worst(picture(2, shift: 2)))),
            ("a dimmed parent", worst(picture(2, dim: 0.7)) < 0.1),
            ("a parent dimmed beyond the tolerance", worst(picture(2, dim: 0.4)) == .infinity && worst(picture(2, dim: 0.4, isDimmed: true)) < 0.1),
            ("a dimmed parent whose markers are shifted", (1.8...2.2).contains(worst(picture(2, shift: 2, dim: 0.4, isDimmed: true)))),
            ("where the covering window is", picture(2, extra: (CGRect(x: 100, y: 20, width: 10, height: 5), orange))
                .map { $0.strangers.count == 1 && $0.strangers[0].box == (200, 40, 219, 49) } ?? false),
            ("a missing marker", worst(picture(2, extra: (CGRect(x: 20, y: 40, width: 40, height: 50), orange))) == .infinity),
            ("the covering window", (picture(2, extra: (CGRect(x: 0, y: 0, width: 10, height: 10), orange))?.forbidden ?? 0) == 400),
            ("a marker in the wrong place", picture(2, extra: (CGRect(x: 308, y: 144, width: 24, height: 24), colors[4]))
                .map { $0.foreign == 2304 && $0.alien == 0 && $0.foreignBox.map { $0 == (616, 288, 663, 335) } == true } ?? false),
            ("a part of something else", picture(2, extra: (CGRect(x: 308, y: 144, width: 24, height: 24), Color(40, 60, 90)))
                .map { $0.foreign == 2304 && $0.alien == 2304 } ?? false),
            ("the background", picture(2).map { $0.background.isNear(Color(191, 191, 191), 8) } ?? false),
            ("a window over the title bar", over(CGRect(x: 0, y: 0, width: 480, height: 28)) == (960 * 56, true)),
            ("a window over the edge", over(CGRect(x: 0, y: 0, width: 20, height: 400)) == (40 * 800, true)),
            ("the same picture, and one of another size", drawn(2).flatMap { normal in
                difference(normal, from: normal).map { $0.count == 0 && drawn(1).flatMap { difference($0, from: normal) } == nil }
            } ?? false),
            ("the cursor at the pointer", cursor(pointer) == 640), ("no cursor", cursor() == 0),
            ("two things around the pointer", around == 0), ("something away from the pointer", farAway == 0),
            ("the cursor and something else", cursor(pointer, CGRect(x: 300, y: 300, width: 4, height: 4)) == 0),
            ("a cursor", (picture(2, extra: (CGRect(x: 150, y: 150, width: 8, height: 12), Color(0, 0, 0)))?.foreign ?? 0) > 300),
        ]
        for (name, passed) in checks where !passed { Run.say("picture check failed: \(name)") }
        Run.say("picture check: \(checks.count { $0.1 }) of \(checks.count) passed")
        return checks.allSatisfy(\.1)
    }
}
