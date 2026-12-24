import AppKit
import SeatCore

/// A text of an app as a prompt shows it: in quotation marks, so nobody takes it for a word of the prompt.
struct AppText: Equatable {
    let shown: String
    /// For VoiceOver. Read out alone, the text could sound like the prompt.
    let spoken: String
    /// All of it, when `shown` is cut.
    let whole: String?
    /// False when there is nothing to read and the prompt says so.
    let isQuote: Bool

    @MainActor
    init(_ raw: String?, missing: Message, width: CGFloat, lines: Int = 1, font: NSFont, text: Localizer) {
        guard let clean = UntrustedText.clean(raw) else {
            (shown, spoken, whole, isQuote) = (text(missing), text(missing), nil, false)
            return
        }
        let quote = UntrustedText.quoted(clean, width: width, lines: lines, font: font)
        shown = quote.text
        spoken = text(.nearbySpoken, clean)
        whole = quote.isCut ? text(.nearbySpoken, UntrustedText.clean(raw, maxLength: Surroundings.maxLength) ?? clean) : nil
        isQuote = true
    }

    /// The app and its window on one line.
    @MainActor
    init(_ window: WindowDescription?, width: CGFloat, font: NSFont, text: Localizer) {
        guard let window else {
            (shown, spoken, whole, isQuote) = (text(.windowUnknown), text(.windowUnknown), nil, false)
            return
        }
        func drawn(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let app = AppText(window.appName, missing: .appUnknown, width: width * 0.3, font: font, text: text)
        let appPart = app.isQuote ? text(.placeApp, app.shown) : app.shown
        let room = width - drawn(appPart + ", " + text(.placeWindow, ""))
        let title = AppText(window.title, missing: .windowUntitled, width: room, font: font, text: text)
        shown = "\(appPart), \(title.isQuote ? text(.placeWindow, title.shown) : title.shown)"
        func names(_ length: Int) -> [String] { [window.appName, window.title].compactMap { UntrustedText.clean($0, maxLength: length) } }
        let known = names(UntrustedText.maxLength)
        spoken = known.isEmpty ? shown : text(.nearbySpoken, known.joined(separator: ", "))
        let isCut = app.whole != nil || title.whole != nil
        whole = isCut ? text(.nearbySpoken, names(Surroundings.maxLength).joined(separator: ", ")) : nil
        isQuote = app.isQuote || title.isQuote
    }

    @MainActor
    func label(font: NSFont, width: CGFloat, maxLines: Int = 1) -> NSTextField {
        let color = isQuote ? NSColor.labelColor : .secondaryLabelColor
        let label = NSTextField.bounded(shown, font: font, color: color, width: width, maxLines: maxLines)
        // The accessibility tree has the cell and not the field.
        label.cell?.setAccessibilityValue(spoken)
        label.toolTip = whole
        return label
    }
}

/// What the app shows around the target of an action, such as the name in the row of a Delete
/// button. The app can write anything there, also in the name of the prompt.
struct AppTexts: Equatable {
    /// Says that the texts come from the app or, without lines, why there are none.
    let label: String
    /// Nearest first.
    let lines: [AppText]

    @MainActor
    init(_ request: ConfirmationRequest, styles: TextStyles, width: CGFloat, text: Localizer) {
        let texts = request.surroundings.texts
        let isDrag = request.intent == .pointerDrag || request.intent == .html5Drag
        label = switch texts?.isEmpty {
        case nil: text(.nearbyUnknown)
        case true?: text(.nearbyNone)
        case false?: text(isDrag ? .nearbyDragLabel : request.names.isEmpty ? .nearbyLabel : .nearbySeveralLabel)
        }
        lines = (texts ?? []).map {
            // Narrower than a line, so the closing quotation mark is always visible.
            AppText($0, missing: .nearbyUnreadable, width: width - 44 * styles.unit, font: styles.font(.body), text: text)
        }
    }
}

/// Sets the texts of the app apart: nothing else in the prompt stands on such a ground. Each is one
/// line of fixed height and nothing is drawn past the edge, so no text leaves its place or moves the
/// buttons.
final class QuoteGround: NSView {
    private let bar: CGFloat

    init(_ lines: [AppText], width: CGFloat, styles: TextStyles) {
        bar = 3 * styles.unit
        super.init(frame: .zero)
        clipsToBounds = true
        let padding = CGSize(width: 10 * styles.unit, height: 5 * styles.unit)
        let stack = NSStackView(views: lines.map { $0.label(font: styles.font(.body), width: width - 2 * padding.width) })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding.width),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: padding.height),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding.height),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).addClip()
        NSColor.quaternarySystemFill.setFill()
        bounds.fill()
        // The ground alone is faint, above all in the dark.
        NSColor.tertiaryLabelColor.setFill()
        CGRect(x: 0, y: 0, width: bar, height: bounds.height).fill()
    }
}
