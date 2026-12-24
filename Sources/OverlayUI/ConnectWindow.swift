import AppKit

/// The one line that an agent app needs to find Polypointer.
final class ConnectView: NSView {
    private static let innerWidth: CGFloat = 420
    private static let margin: CGFloat = 20

    private let text: Localizer
    private let command: String
    private let onCopy: @MainActor (String) -> Void
    private var copyButton: PageButton!

    init(
        command: String, text: Localizer, styles: TextStyles = TextStyles(), onCopy: @escaping @MainActor (String) -> Void,
        onDone: @escaping @MainActor () -> Void
    ) {
        (self.text, self.command, self.onCopy) = (text, command, onCopy)
        super.init(frame: .zero)
        copyButton = PageButton(text(.connectCopy), styles) { [weak self] in self?.copyCommand() }
        // Wide enough for both words, so nothing moves when one takes the place of the other.
        let words = [text(.connectCopied), text(.connectCopy)].map { word in
            copyButton.title = word
            return copyButton.fittingSize.width
        }
        copyButton.widthAnchor.constraint(equalToConstant: max(words[0], words[1])).isActive = true
        let unit = styles.unit, width = Self.innerWidth * unit, padding = 12 * unit
        let line = NSTextField(wrappingLabelWithString: command), size = styles.font(.callout).pointSize
        line.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        line.preferredMaxLayoutWidth = width - 2 * padding - max(words[0], words[1]) - 8 * unit
        line.widthAnchor.constraint(equalToConstant: line.preferredMaxLayoutWidth).isActive = true
        let commandRow = NSStackView(views: [line, copyButton]), space = NSView()
        commandRow.spacing = 8 * unit
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [space, PageButton.done(text, styles, onPress: onDone)])
        footer.widthAnchor.constraint(equalToConstant: width).isActive = true
        let column = styles.stack([
            styles.paragraph(text(.connectAdd), width: width), GroupView([commandRow], padding: padding),
            styles.paragraph(text(.connectAsks), width: width), styles.paragraph(text(.connectWindows), width: width), footer,
        ], spacing: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        let margin = Self.margin * unit
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width + 2 * margin),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            column.topAnchor.constraint(equalTo: topAnchor, constant: margin),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -margin),
        ])
        setFrameSize(fittingSize)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func copyCommand() {
        onCopy(command)
        copyButton.title = text(.connectCopied)
    }
}

/// Opened by the person, from the menu or the start page.
@MainActor
final class ConnectWindow {
    private let command: String
    private let text: Localizer
    private var window: NSWindow?

    init(command: String, text: Localizer) {
        (self.command, self.text) = (command, text)
    }

    func open() { prepared().openAsPage() }

    /// The window as it is at each opening, not on the screen yet.
    func prepared() -> NSWindow {
        let window = window ?? .page(text(.connectTitle))
        self.window = window
        let view = ConnectView(command: command, text: text, onCopy: {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString($0, forType: .string)
        }, onDone: { [weak window] in window?.performClose(nil) })
        window.setPage(view)
        return window
    }

    func close() { window?.close() }
}
