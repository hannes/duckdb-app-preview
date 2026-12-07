// The two small views of "preview a part of the statement": the hint that appears beside a
// CTE or subquery when the pointer rests on it, and the row of crumbs under the editor that
// says what the preview is of (whole query › cte › subquery) and lets it be chosen.
import AppKit
import Workbench

/// "Preview this CTE": a small button in the colours of the editor. It is the thing to
/// click; a click on the text itself only ever places the cursor.
final class PreviewHintPill: NSButton {
    static let height: CGFloat = 18
    private var theme = EditorTheme(dark: false)
    private var isPointerInside = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: PreviewHintPill.height))
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = PreviewHintPill.height / 2
        isHidden = true
        refusesFirstResponder = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// - Parameter unavailable: why the part cannot be previewed alone; the pill then says
    ///   so and does nothing.
    func show(_ title: String, unavailable: String?, theme: EditorTheme, fontSize: CGFloat) {
        self.theme = theme
        isEnabled = unavailable == nil
        // "depends on the outer query" -> "Depends on the outer query"
        let text = unavailable.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? title
        let color = isEnabled ? (theme.color(.keyword) ?? .labelColor) : theme.lineNumber
        let font = NSFont.systemFont(ofSize: max(10, min(fontSize - 2, 12)), weight: .medium)
        let label = NSMutableAttributedString()
        if isEnabled, let image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: font.pointSize - 1, weight: .medium)) {
            let attachment = NSTextAttachment()
            attachment.image = image.tinted(color)
            label.append(NSAttributedString(attachment: attachment))
            label.append(NSAttributedString(string: " "))
        }
        label.append(NSAttributedString(string: text))
        label.addAttributes([.font: font, .foregroundColor: color], range: NSRange(location: 0, length: label.length))
        attributedTitle = label
        toolTip = unavailable == nil
            ? "Click to preview only this part while you work on it. ⌘-click anywhere inside it does the same; ⌃⌘↑ widens, Esc goes back to the whole query."
            : "This part cannot be previewed alone: it \(unavailable ?? "needs the query around it")."
        setAccessibilityLabel(text)
        frame.size = NSSize(width: ceil(label.size().width) + 18, height: PreviewHintPill.height)
        refresh()
        isHidden = false
    }

    private func refresh() {
        let tint = isEnabled ? (theme.color(.keyword) ?? .labelColor) : theme.lineNumber
        layer?.backgroundColor = tint.withAlphaComponent(isPressed ? 0.34 : (isPointerInside && isEnabled ? 0.24 : 0.13)).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    // The click is taken here, by the pill itself, and not left to the button's own tracking
    // of the mouse: down marks it, up inside it acts. (It is a small thing inside a text
    // view; nothing of a click on it may reach the text.)
    private var isPressed = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        isPressed = isEnabled
        refresh()
    }
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let acted = isPressed && bounds.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        refresh()
        if acted, let action { NSApp.sendAction(action, to: target, from: self) }
    }
    override func mouseEntered(with event: NSEvent) { isPointerInside = true; refresh() }
    override func mouseExited(with event: NSEvent) { isPointerInside = false; refresh() }
    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } else { addCursorRect(bounds, cursor: .arrow) }
    }
}

private extension NSImage {
    /// The (template) image in one colour, for use inside text.
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The crumbs under the editor: what the live preview is of, from the whole query down to the
/// part the cursor is in. The one that is previewed stands out; the others are there to be
/// clicked.
final class EditorCrumbBar: NSView {
    static let height: CGFloat = 22
    var theme = EditorTheme(dark: false) { didSet { rebuild() } }
    /// A crumb was clicked: its position (0 is the whole query).
    var onChoose: ((Int) -> Void)?

    private let stack = NSStackView()
    private var crumbs: [PreviewTargetInfo] = []
    private var current: PreviewTargetInfo?
    private var isLive = true
    private var label = PreviewCrumbLabel(isLive: true, paneShowsPreview: true)
    private var note: String?
    private var action: String?
    private let noteLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    /// The button beside the note was clicked ("Run statements above").
    var onAction: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 3
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.alignment = .right
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(noteLabel)
        actionButton.bezelStyle = .inline
        actionButton.controlSize = .small
        actionButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        actionButton.target = self
        actionButton.action = #selector(acted(_:))
        actionButton.refusesFirstResponder = true
        actionButton.isHidden = true
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(actionButton)
        NSLayoutConstraint.activate([
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            noteLabel.leadingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor, constant: 16),
            noteLabel.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -8),
            noteLabel.firstBaselineAnchor.constraint(equalTo: stack.firstBaselineAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Preview target")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        theme.background.setFill()
        bounds.fill()
        theme.gutterSeparator.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    /// - Parameters:
    ///   - crumbs: the whole query first, then the parts that hold the cursor.
    ///   - current: the one that is previewed.
    ///   - note: one line about why nothing new is previewed (`PreviewState.note`).
    ///   - action: the title of a button beside the note (`onAction`), when there is something to do about it.
    ///   - paneShowsPreview: whether the rows under the editor are the preview (`QueryEditing.resultPaneShowsPreview`).
    func show(_ crumbs: [PreviewTargetInfo], current: PreviewTargetInfo?, live: Bool, note: String?, action: String? = nil, paneShowsPreview: Bool = true) {
        let label = PreviewCrumbLabel(isLive: live, paneShowsPreview: paneShowsPreview)
        guard crumbs != self.crumbs || current != self.current || live != isLive || note != self.note || action != self.action || label != self.label else { return }
        self.label = label
        self.action = action
        self.crumbs = crumbs
        self.current = current
        isLive = live
        self.note = note
        rebuild()
    }

    private func rebuild() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let size = NSFont.smallSystemFontSize
        func label(_ text: String, _ color: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: size)
            field.textColor = color
            return field
        }
        let dim = theme.lineNumber
        noteLabel.stringValue = isLive ? (note ?? "") : ""
        noteLabel.textColor = dim
        noteLabel.toolTip = note
        actionButton.title = action ?? ""
        actionButton.isHidden = action == nil
        // (A hidden button still has its width: the note keeps clear of where it would be.)
        stack.addArrangedSubview(label(self.label.leadIn, dim))
        guard self.label.showsCrumbs else { return needsDisplay = true }
        let emphasis = self.label.emphasisesCurrent
        for (index, crumb) in crumbs.enumerated() {
            if index > 0 { stack.addArrangedSubview(label("›", dim)) }
            let isCurrent = crumb == current
            let button = NSButton(title: "", target: self, action: #selector(chosen(_:)))
            button.isBordered = false
            button.tag = index
            button.refusesFirstResponder = true
            button.isEnabled = crumb.unavailable == nil
            // While the rows below are not the preview, the crumbs only name the target:
            // all quiet, none set off as "this is what you see".
            let color: NSColor = crumb.unavailable != nil ? dim.withAlphaComponent(0.6)
                : (!emphasis ? dim : (isCurrent ? theme.foreground : (theme.color(.keyword) ?? theme.foreground)))
            button.attributedTitle = NSAttributedString(string: crumb.title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: isCurrent && emphasis ? .semibold : .regular), .foregroundColor: color])
            button.toolTip = self.label.help(for: crumb, isCurrent: isCurrent)
            button.setAccessibilityLabel(crumb.title + (isCurrent ? (emphasis ? ", previewed" : ", preview target") : ""))
            stack.addArrangedSubview(button)
        }
        needsDisplay = true
    }

    @objc private func acted(_ sender: Any?) {
        onAction?()
    }

    @objc private func chosen(_ sender: NSButton) {
        onChoose?(sender.tag)
    }
}

/// What a function is, on a small card under its name: the signature, and below it what
/// the engine says it does. A subview of the text view (it scrolls with the text and takes
/// no keys).
final class FunctionDocumentationCard: NSView {
    static let maxWidth: CGFloat = 420
    private var signature = NSAttributedString()
    private var text = NSAttributedString()
    private var theme = EditorTheme(dark: false)
    private(set) var documentation: FunctionDocumentation?
    private let inset = NSSize(width: 10, height: 7)

    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }        // clicks go to the text

    /// - Parameter strong: a part of the signature to set in bold (the parameter the cursor is in).
    func show(_ documentation: FunctionDocumentation, strong: NSRange? = nil, theme: EditorTheme, font: NSFont) {
        self.documentation = documentation
        self.theme = theme
        let mono = NSFont.monospacedSystemFont(ofSize: max(10, font.pointSize - 1), weight: strong == nil ? .medium : .regular)
        let line = NSMutableAttributedString(string: documentation.signature ?? documentation.name, attributes: [.font: mono, .foregroundColor: strong == nil ? theme.foreground : theme.lineNumber])
        if let strong, strong.location + strong.length <= line.length {
            line.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: mono.pointSize, weight: .bold), .foregroundColor: theme.foreground], range: strong)
        }
        signature = line
        text = NSAttributedString(string: documentation.text ?? "", attributes: [.font: NSFont.systemFont(ofSize: max(10, font.pointSize - 2)), .foregroundColor: theme.lineNumber])
        let room = NSSize(width: FunctionDocumentationCard.maxWidth - 2 * inset.width, height: 400)
        let first = signature.boundingRect(with: room, options: [.usesLineFragmentOrigin])
        let second = text.length > 0 ? text.boundingRect(with: room, options: [.usesLineFragmentOrigin]) : .zero
        setFrameSize(NSSize(width: ceil(max(first.width, second.width)) + 2 * inset.width,
                            height: ceil(first.height) + (text.length > 0 ? ceil(second.height) + 3 : 0) + 2 * inset.height))
        setAccessibilityLabel([documentation.signature, documentation.text].compactMap { $0 }.joined(separator: ". "))
        isHidden = false
        needsDisplay = true
    }

    func hide() {
        documentation = nil
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (theme.isDark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.975, alpha: 1)).setFill()
        shape.fill()
        theme.lineNumber.withAlphaComponent(0.35).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let room = NSSize(width: bounds.width - 2 * inset.width, height: 400)
        let first = signature.boundingRect(with: room, options: [.usesLineFragmentOrigin])
        signature.draw(with: NSRect(x: inset.width, y: inset.height, width: room.width, height: ceil(first.height)), options: [.usesLineFragmentOrigin])
        if text.length > 0 {
            text.draw(with: NSRect(x: inset.width, y: inset.height + ceil(first.height) + 3, width: room.width, height: bounds.height), options: [.usesLineFragmentOrigin])
        }
    }
}
