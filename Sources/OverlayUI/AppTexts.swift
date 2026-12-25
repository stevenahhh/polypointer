import AppKit
import SeatCore

/// What the app shows around the target of an action, such as the name in the row of a Delete
/// button. The app can write anything there, also in the name of the prompt.
struct AppTexts: Equatable {
    struct Line: Equatable {
        /// In quotation marks, unless the prompt says that the text cannot be read. What the prompt says about it follows
        /// after them, so the app cannot say it.
        let shown: String
        let spoken: String
        let isQuote: Bool

        @MainActor
        init(_ raw: String, isValueHidden: Bool = false, leftOut: Int = 0, text: Localizer) {
            let remarks = (isValueHidden ? [text(.nearbyHidden)] : []) + (leftOut > 0 ? [text(.nearbyMore, String(leftOut))] : [])
            let end = remarks.map { " \($0)" }.joined()
            let width = AppTexts.quoteWidth - (end as NSString).size(withAttributes: [.font: AppTexts.font]).width
            // Read aloud as it is drawn, with the same cut.
            let drawn = UntrustedText.clean(raw).map { UntrustedText.quotable($0, width: width, font: AppTexts.font) }
            isQuote = drawn != nil
            shown = (drawn.map(UntrustedText.quoted) ?? text(.nearbyUnreadable)) + end
            spoken = (drawn.map { text(.nearbySpoken, $0) } ?? text(.nearbyUnreadable)) + end
        }
    }

    @MainActor static let font = NSFont.systemFont(ofSize: 13)
    /// Narrower than a line, so the closing quotation mark is always visible.
    static let quoteWidth: CGFloat = 316

    /// Says that the texts come from the app or, without lines, why there are none.
    let label: String
    /// Nearest first.
    let lines: [Line]

    @MainActor
    init(_ request: ConfirmationRequest, text: Localizer) {
        let texts = request.surroundings.texts
        let isDrag = request.intent == .pointerDrag || request.intent == .html5Drag
        label = switch texts?.isEmpty {
        case nil: text(.nearbyUnknown)
        case true?: text(request.surroundings.leftOut == 0 ? .nearbyNone : .nearbyLeftOut)
        case false?: text(isDrag ? .nearbyDragLabel : .nearbyLabel)
        }
        let surroundings = request.surroundings, last = (texts ?? []).count - 1
        lines = (texts ?? []).enumerated().map { place, raw in
            Line(raw, isValueHidden: surroundings.hiddenValues.contains(place), leftOut: place == last ? surroundings.leftOut : 0, text: text)
        }
    }

    @MainActor
    func view(width: CGFloat) -> NSView {
        let views: [NSView] = [NSTextField.wrapping(label, font: Self.font, color: .secondaryLabelColor, width: width)]
        let stack = NSStackView(views: lines.isEmpty ? views : views + [QuoteGround(lines, width: width)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        return stack
    }
}

/// Sets the texts of the app apart: nothing else in the prompt stands on such a ground. Each is one
/// line of fixed height and nothing is drawn past the edge, so no text leaves its place or moves the
/// buttons.
final class QuoteGround: NSView {
    private static let padding = CGSize(width: 10, height: 5)

    init(_ lines: [AppTexts.Line], width: CGFloat) {
        super.init(frame: .zero)
        clipsToBounds = true
        let stack = NSStackView(views: lines.map { line in
            let label = NSTextField.bounded(
                line.shown, font: AppTexts.font, color: line.isQuote ? .labelColor : .secondaryLabelColor,
                width: width - 2 * Self.padding.width, maxLines: 1
            )
            // The accessibility tree has the cell and not the field. Read out alone, a text could sound like
            // the prompt.
            label.cell?.setAccessibilityValue(line.spoken)
            return label
        })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.padding.width),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.padding.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.padding.height),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.padding.height),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).addClip()
        NSColor.quaternarySystemFill.setFill()
        bounds.fill()
        // The ground alone is faint, above all in the dark.
        NSColor.tertiaryLabelColor.setFill()
        CGRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
}
