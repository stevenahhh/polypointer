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
    /// Words of ours about it. They have a place of their own, so no text of an app reaches or moves them.
    let remark: String?

    /// Words of ours in a place that an app text would have: the app gave nothing to read.
    init(ours words: String) {
        (shown, lines, spoken, whole, remark) = (words, 1, words, nil, nil)
    }

    /// Nil when there is nothing to read.
    @MainActor
    init?(_ raw: String?, style: AppBox.Style, remark: String? = nil, width: CGFloat, styles: TextStyles, text: Localizer) {
        guard let clean = UntrustedText.clean(raw) else { return nil }
        let font = style.font(styles), long: String?
        var heard: String?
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
        case .nearby:
            // The value of a field can stand here, so no more of it is read aloud than is drawn.
            (shown, heard) = UntrustedText.quotedField(raw, width: width, font: font)
            long = UntrustedText.cleanName(raw, maxLength: Self.wholeLength)
        }
        lines = UntrustedText.isDrawn(shown, width: width, lines: 1, font: font) ? 1 : style.maxLines
        let more = long ?? clean
        spoken = text(.nearbySpoken, heard ?? (style == .plain ? clean : more))
        whole = shown == UntrustedText.quote(more) ? nil : text(.nearbySpoken, more)
        self.remark = remark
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
        /// A text around the target, or a field there with its value.
        case nearby
        /// What tells two of them apart is often at the end.
        case window, identifier, path

        /// The last word of a name can be the one that matters, so names get a second line.
        var maxLines: Int {
            switch self {
            case .target, .control, .path: 2
            case .plain, .nearby, .window, .identifier: 1
            }
        }

        @MainActor
        func font(_ styles: TextStyles) -> NSFont {
            switch self {
            case .target: styles.font(.title2, .semibold)
            case .control: styles.font(.title3, .semibold)
            case .plain, .nearby, .window, .identifier, .path: styles.font(.body)
            }
        }
    }

    /// What the app gave for one label.
    struct Field {
        let label: Message
        var style = Style.plain
        let raws: [String?]
        /// Words of ours for the row when nothing in `raws` could be read, so the row stands in its place.
        var ifUnread: Message?
        /// The places in `raws` that only name a field, because its value is or may be secret.
        var hiddenValues: Set<Int> = []
    }

    struct Row: Equatable {
        let label: String
        let style: Style
        let texts: [AppText]
    }

    static let padding = CGSize(width: 10, height: 8)
    static let columnSpacing: CGFloat = 10
    static let remarkSpacing: CGFloat = 6

    let rows: [Row]
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    /// What a remark takes from the place of the text before it.
    let remarkWidth: CGFloat
    /// The labels for which a text was missing or could not be read. The prompt says so in words of its own.
    let gaps: Set<Message>

    @MainActor
    init(_ fields: [Field], width: CGFloat, styles: TextStyles, text: Localizer) {
        let fields = fields.filter { !$0.raws.isEmpty }, font = Self.labelFont(styles)
        // A label keeps 2 points free on both sides.
        func place(for label: String) -> CGFloat { ceil((label as NSString).size(withAttributes: [.font: font]).width) + 4 }
        let labelWidth = fields.map { place(for: text($0.label)) }.max() ?? 0
        let valueWidth = width - (2 * Self.padding.width + Self.columnSpacing) * styles.unit - labelWidth
        let hidden = text(.nearbyHidden), remarkWidth = place(for: hidden) + Self.remarkSpacing * styles.unit
        func appText(_ field: Field, _ place: Int) -> AppText? {
            let remark = field.hiddenValues.contains(place) ? hidden : nil, room = remark == nil ? valueWidth : valueWidth - remarkWidth
            return AppText(field.raws[place], style: field.style, remark: remark, width: room, styles: styles, text: text)
        }
        var gaps: Set<Message> = []
        rows = fields.compactMap { field in
            var texts = field.raws.indices.compactMap { appText(field, $0) }
            if texts.count < field.raws.count { gaps.insert(field.label) }
            if texts.isEmpty, let words = field.ifUnread { texts = [AppText(ours: text(words))] }
            return texts.isEmpty ? nil : Row(label: text(field.label), style: field.style, texts: texts)
        }
        (self.labelWidth, self.valueWidth, self.remarkWidth, self.gaps) = (labelWidth, valueWidth, remarkWidth, gaps)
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
            let label = Self.label(row.label, styles)
            for (index, text) in row.texts.enumerated() {
                let value = text.remark.map { Self.line(text, row.style, $0, box, styles) }
                    ?? Self.field(text, row.style, width: box.valueWidth, styles: styles)
                cells.append([index == 0 ? label : NSGridCell.emptyContentView, value])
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

    private static func label(_ words: String, _ styles: TextStyles) -> NSTextField {
        let label = NSTextField(labelWithString: words)
        label.font = AppBox.labelFont(styles)
        label.textColor = .quietLabelColor
        return label
    }

    /// What we say about a text stands at the right edge, wherever the text ends.
    private static func line(_ text: AppText, _ style: AppBox.Style, _ remark: String, _ box: AppBox, _ styles: TextStyles) -> NSView {
        let label = label(remark, styles)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: box.remarkWidth - AppBox.remarkSpacing * styles.unit).isActive = true
        let line = NSStackView(views: [field(text, style, width: box.valueWidth - box.remarkWidth, styles: styles), label])
        line.alignment = .firstBaseline
        line.spacing = AppBox.remarkSpacing * styles.unit
        return line
    }

    private static func field(_ text: AppText, _ style: AppBox.Style, width: CGFloat, styles: TextStyles) -> NSTextField {
        let font = style.font(styles)
        let field = NSTextField.bounded(text.shown, font: font, color: .labelColor, width: width, maxLines: text.lines)
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        field.heightAnchor.constraint(equalToConstant: CGFloat(text.lines) * NSTextField.lineHeight(font) + 2).isActive = true
        // The accessibility tree has the cell and not the field.
        field.cell?.setAccessibilityValue(text.spoken)
        field.toolTip = text.whole
        // AppKit gives VoiceOver the tooltip as help, and it holds more than is drawn.
        if style == .nearby { field.cell?.setAccessibilityHelp("") }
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
