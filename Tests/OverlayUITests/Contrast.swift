import AppKit

/// As the guidelines for accessible content of the web measure it.
enum Contrast {
    static func luminance(_ color: NSColor) -> CGFloat {
        guard let color = color.usingColorSpace(.sRGB) else { return .nan }
        func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }

    /// `color` as it is seen on `ground`, in the current appearance.
    static func over(_ color: NSColor, _ ground: NSColor) -> NSColor {
        guard let color = color.usingColorSpace(.sRGB), let ground = ground.usingColorSpace(.sRGB) else { return .clear }
        let alpha = color.alphaComponent
        func mixed(_ one: CGFloat, _ other: CGFloat) -> CGFloat { one * alpha + other * (1 - alpha) }
        return NSColor(
            srgbRed: mixed(color.redComponent, ground.redComponent), green: mixed(color.greenComponent, ground.greenComponent),
            blue: mixed(color.blueComponent, ground.blueComponent), alpha: 1
        )
    }

    static func ratio(_ one: CGFloat, _ other: CGFloat) -> CGFloat { (max(one, other) + 0.05) / (min(one, other) + 0.05) }
}
