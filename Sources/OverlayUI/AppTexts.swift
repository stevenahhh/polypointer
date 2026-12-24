import AppKit

/// A text that comes from an app, cleaned, in quotation marks and cut to its place. The marks only help, since
/// an app can write one that looks the same: `AppBoxView` is the only view that shows such a text.
struct AppText: Equatable {
    let shown: String
    /// As many as it needs, and never more than its style allows.
    let lines: Int
    /// For VoiceOver. Read out alone, the text could sound like the prompt.
    let spoken: String
    /// More of it, when `shown` is cut.
    let whole: String?

    /// Nil when there is nothing to read.
    @MainActor
    init?(_ raw: String?, style: AppBox.Style, width: CGFloat, styles: TextStyles, text: Localizer) {
        guard let clean = UntrustedText.clean(raw) else { return nil }
        let font = style.font(styles), long: String?
        switch style {
        case .target, .control, .window:
            shown = UntrustedText.quotedName(raw, width: width, lines: style.maxLines, font: font)
            long = UntrustedText.cleanName(raw, maxLength: Self.wholeLength)
        case .identifier, .path:
            shown = UntrustedText.quotedPath(raw, width: width, lines: style.maxLines, font: font)
            long = UntrustedText.cleanName(raw, maxLength: Self.wholeLength)
        case .plain:
            shown = UntrustedText.quoted(clean, width: width, lines: style.maxLines, font: font).text
            long = UntrustedText.clean(raw, maxLength: Self.wholeLength)
        }
        lines = UntrustedText.isDrawn(shown, width: width, lines: 1, font: font) ? 1 : style.maxLines
        let more = long ?? clean
        spoken = text(.nearbySpoken, style == .plain ? clean : more)
        whole = shown == UntrustedText.quote(more) ? nil : text(.nearbySpoken, more)
    }

    private static let wholeLength = 200
}

/// All that an app says in one prompt, each text in a place that we label. It can write anything there, also
/// in the name of the prompt.
struct AppBox: Equatable {
    enum Style {
        /// What the action is aimed at; the largest text of the box.
        case target
        /// One of several controls that one press sets off.
        case control
        case plain
        /// What tells two of them apart is often at the end.
        case window, identifier, path

        /// The last word of a name can be the one that matters, so names get a second line.
        var maxLines: Int {
            switch self {
            case .target, .control, .path: 2
            case .plain, .window, .identifier: 1
            }
        }

        @MainActor
        func font(_ styles: TextStyles) -> NSFont {
            switch self {
            case .target: styles.font(.title2, .semibold)
            case .control: styles.font(.title3, .semibold)
            case .plain, .window, .identifier, .path: styles.font(.body)
            }
        }
    }

    /// What the app gave for one label.
    struct Field {
        let label: Message
        var style = Style.plain
        let raws: [String?]
    }

    struct Row: Equatable {
        let label: String
        let style: Style
        let texts: [AppText]
    }

    static let padding = CGSize(width: 10, height: 8)
    static let columnSpacing: CGFloat = 10

    let rows: [Row]
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    /// The labels for which a text was missing or could not be read. The prompt says so in words of its own.
    let gaps: Set<Message>

    @MainActor
    init(_ fields: [Field], width: CGFloat, styles: TextStyles, text: Localizer) {
        let fields = fields.filter { !$0.raws.isEmpty }, font = Self.labelFont(styles)
        // A label keeps 2 points free on both sides.
        let labelWidth = fields.map { ceil((text($0.label) as NSString).size(withAttributes: [.font: font]).width) + 4 }.max() ?? 0
        let valueWidth = width - (2 * Self.padding.width + Self.columnSpacing) * styles.unit - labelWidth
        var gaps: Set<Message> = []
        rows = fields.compactMap { field in
            let texts = field.raws.compactMap { AppText($0, style: field.style, width: valueWidth, styles: styles, text: text) }
            if texts.count < field.raws.count { gaps.insert(field.label) }
            return texts.isEmpty ? nil : Row(label: text(field.label), style: field.style, texts: texts)
        }
        (self.labelWidth, self.valueWidth, self.gaps) = (labelWidth, valueWidth, gaps)
    }

    @MainActor static func labelFont(_ styles: TextStyles) -> NSFont { styles.font(.subheadline) }
}

/// The one ground in a prompt on which texts of an app stand. Its border is a line and not only a color. Every
/// text has a place of fixed width, one or two lines high, and nothing is drawn past the border. So no text
/// reaches a label or leaves the box, and what stands below moves by whole lines at most.
final class AppBoxView: NSView {
    private let isStrong: Bool

    /// `isStrong` for Increase Contrast.
    init(_ box: AppBox, styles: TextStyles, isStrong: Bool) {
        self.isStrong = isStrong
        super.init(frame: .zero)
        clipsToBounds = true
        var cells: [[NSView]] = [], starts: [Int] = []
        for row in box.rows {
            starts.append(cells.count)
            let label = NSTextField(labelWithString: row.label)
            label.font = AppBox.labelFont(styles)
            label.textColor = .quietLabelColor
            for (index, text) in row.texts.enumerated() {
                let field = Self.field(text, row.style, width: box.valueWidth, styles: styles)
                cells.append([index == 0 ? label : NSGridCell.emptyContentView, field])
            }
        }
        let grid = NSGridView(views: cells), unit = styles.unit
        grid.rowSpacing = 0
        grid.columnSpacing = AppBox.columnSpacing * unit
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).width = box.labelWidth
        grid.column(at: 1).width = box.valueWidth
        for start in starts.dropFirst() { grid.row(at: start).topPadding = styles.gap(5) }
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        let padding = AppBox.padding
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding.width * unit),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding.width * unit),
            grid.topAnchor.constraint(equalTo: topAnchor, constant: styles.gap(padding.height)),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -styles.gap(padding.height)),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    private static func field(_ text: AppText, _ style: AppBox.Style, width: CGFloat, styles: TextStyles) -> NSTextField {
        let font = style.font(styles)
        let field = NSTextField.bounded(text.shown, font: font, color: .labelColor, width: width, maxLines: text.lines)
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        field.heightAnchor.constraint(equalToConstant: CGFloat(text.lines) * NSTextField.lineHeight(font) + 2).isActive = true
        // The accessibility tree has the cell and not the field.
        field.cell?.setAccessibilityValue(text.spoken)
        field.toolTip = text.whole
        return field
    }

    override func draw(_ dirtyRect: NSRect) {
        let line: CGFloat = isStrong ? 2 : 1
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2), xRadius: 6, yRadius: 6)
        NSColor.quaternarySystemFill.setFill()
        shape.fill()
        (isStrong ? NSColor.labelColor : .boxBorderColor).setStroke()
        shape.lineWidth = line
        shape.stroke()
    }
}
