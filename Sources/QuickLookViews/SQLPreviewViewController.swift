// What Quick Look shows for a SQL file: a line about the file (its name, how many statements
// and lines, its size) and below it the text, laid out and coloured by SQLPreview, in the
// colours of the app's editor (DuckDB's own, light and dark), monospaced, to be selected and
// scrolled, not to be changed; or one plain sentence when the file is not text. AppKit only.
//
// Everything that comes from the file (its text, its name) is put on screen as plain text:
// attributed strings made here from plain strings, with a font and a colour and nothing else.
// Nothing of it is parsed as markup, made a link, opened, or run.
import AppKit
import LauncherCore
import PreviewSupport
import SQLPreview
import Workbench

/// The editor's colours for a preview: the values of DuckDBColors, by the role of a token.
public struct PreviewTheme {
    public let scheme: DuckDBColors.Scheme
    public init(dark: Bool) { scheme = DuckDBColors.scheme(dark: dark) }
    public init(appearance: NSAppearance) { self.init(dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }
    public var background: NSColor { Self.color(scheme.background) }
    public var foreground: NSColor { Self.color(scheme.foreground) }
    /// The colour of a token; plain text has the text colour.
    public func color(_ role: SyntaxRole) -> NSColor {
        switch role {
        case .plain: return foreground
        case .keyword: return Self.color(scheme.keyword)
        case .string: return Self.color(scheme.string)
        case .number: return Self.color(scheme.number)
        case .comment: return Self.color(scheme.comment)
        case .function: return Self.color(scheme.function)
        }
    }
}

open class SQLPreviewViewController: NSViewController {
    /// "orders.sql   12 statements · 340 lines · 14 KB · formatted".
    public let header = NSTextField(labelWithString: "")
    public let textView = NSTextView()
    /// The sentence that stands in for the text.
    public let message = NSTextField(wrappingLabelWithString: "")
    public private(set) var shown: SQLPreviewDocument?
    private var shownName = ""
    private let scroll = NSScrollView()
    public var limits = SQLPreviewLimits()
    /// Without the line about the file: for SQL that is shown inside another preview. Set
    /// before the view is loaded.
    public var showsHeader = true
    /// The short overview in place of the text view where the view is small (PreviewSizing).
    /// False for text that is a part of another preview. Set before the view is loaded.
    public var adaptsToSize = true
    /// The size at which all of it shows, for whoever has a say in the size. (Not
    /// preferredContentSize: AppKit holds a controller's view to that, in a pane of 200
    /// points too, and what the pane then shows is a corner of a view that is far larger.)
    public private(set) var idealSize = NSSize.zero
    let faces = PreviewFaces()
    /// The short overview is what shows now.
    public var isCompact: Bool { faces.isCompact }
    /// What the short overview says.
    public var compact: CompactContent { faces.compact.content }
    /// The size of the editor's text in the app, unless the person chose another there.
    public static let fontSize: CGFloat = 13

    open override func loadView() {
        let root = Backdrop(frame: NSRect(x: 0, y: 0, width: 900, height: 560))
        root.appearanceChanged = { [weak self] in self?.paint() }
        header.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        header.textColor = .secondaryLabelColor
        header.lineBreakMode = .byTruncatingTail
        header.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.usesFindBar = false
        textView.textContainerInset = NSSize(width: 10, height: 8)
        // Lines are not wrapped: a line of SQL is as long as it is, and the view scrolls.
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = []
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        message.font = .systemFont(ofSize: 13)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.isSelectable = false
        message.translatesAutoresizingMaskIntoConstraints = false
        message.isHidden = true
        header.isHidden = !showsHeader
        // (Neither line of text makes the view wider than it is given.)
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        faces.install(in: root)
        let full = faces.full
        full.addSubview(header)
        full.addSubview(scroll)
        full.addSubview(message)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: full.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: full.trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: full.topAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: full.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: full.trailingAnchor),
            showsHeader ? scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 5) : scroll.topAnchor.constraint(equalTo: full.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: full.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: full.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: full.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: full.widthAnchor, constant: -80),
        ])
        view = root
    }

    open override func viewDidLayout() {
        super.viewDidLayout()
        faces.update(size: view.bounds.size, adapts: adaptsToSize)
    }

    /// The text itself, of which the overview draws the first lines that fit.
    public nonisolated static func compact(_ outcome: Result<SQLPreviewDocument, SQLPreviewError>) -> CompactContent {
        switch outcome {
        case .failure(let error): return CompactContent(sentence: error.sentence)
        case .success(let document): return CompactContent(code: document)
        }
    }

    /// Reads the file off the main thread and shows what came of it; `completion` is called on
    /// the main thread when the view is ready, text or sentence.
    public func preview(_ file: URL, completion: @escaping () -> Void) {
        _ = view
        let limits = limits
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = SQLPreview.read(file, limits: limits)
            DispatchQueue.main.async {
                self.show(outcome, name: file.lastPathComponent)
                completion()
            }
        }
    }

    /// Fills the view. Main thread. `name` is the file's name, for the header only.
    public func show(_ outcome: Result<SQLPreviewDocument, SQLPreviewError>, name: String) {
        _ = view
        faces.compact.content = Self.compact(outcome)
        shownName = PreviewText.oneLine(name, limit: 80)
        switch outcome {
        case .failure(let error):
            shown = nil
            scroll.isHidden = true
            header.stringValue = ""
            textView.string = ""
            message.stringValue = error.sentence
            message.isHidden = false
        case .success(let document):
            shown = document
            message.isHidden = true
            scroll.isHidden = false
            paint()
            let lines = CGFloat(min(40, max(8, document.text.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 })))
            idealSize = NSSize(width: 820, height: min(800, lines * 18 + 60))
        }
    }

    /// The text in the colours of the appearance the view has now.
    private func paint() {
        guard let document = shown, let storage = textView.textStorage else { return }
        let theme = PreviewTheme(appearance: view.effectiveAppearance)
        storage.setAttributedString(Self.attributed(document, theme: theme))
        textView.backgroundColor = theme.background
        scroll.backgroundColor = theme.background
        textView.insertionPointColor = theme.foreground
        header.attributedStringValue = Self.headerLine(document, name: shownName)
    }

    /// The document as text with a font and colours, and nothing else.
    public static func attributed(_ document: SQLPreviewDocument, theme: PreviewTheme, font: NSFont? = nil) -> NSAttributedString {
        let font = font ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let text = NSMutableAttributedString(string: document.text, attributes: [.font: font, .foregroundColor: theme.foreground])
        let length = text.length
        for run in document.runs where run.range.location >= 0 && run.range.location + run.range.length <= length {
            text.addAttribute(.foregroundColor, value: theme.color(run.role), range: run.range)
        }
        return text
    }

    static func headerLine(_ document: SQLPreviewDocument, name: String) -> NSAttributedString {
        let size = NSFont.smallSystemFontSize
        let line = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor])
        line.append(NSAttributedString(string: "   " + headerText(document), attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]))
        return line
    }

    /// "12 statements · 340 lines · 14 KB · formatted".
    public nonisolated static func headerText(_ document: SQLPreviewDocument) -> String {
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        func number(_ value: Int) -> String { numbers.string(from: NSNumber(value: value)) ?? String(value) }
        var parts: [String] = []
        if let statements = document.statements { parts.append(statements == 1 ? "1 statement" : "\(number(statements)) statements") }
        if document.isCut {
            parts.append(document.lines == 1 ? "the first line" : "the first \(number(document.lines)) lines")
        } else {
            parts.append(document.lines == 1 ? "1 line" : "\(number(document.lines)) lines")
        }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(document.fileSize), countStyle: .file))
        switch document.layout {
        case .formatted:
            parts.append(document.leftAsWritten == 0 ? "formatted" : "formatted, \(number(document.leftAsWritten)) as written")
        case .asWritten: break
        case .tookTooLong: parts.append("shown as written")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: pictures

    /// The view as Quick Look would show it, as PNG, in the given appearance: for pictures
    /// and for the tests. Needs no screen.
    public func png(size: NSSize, appearance: NSAppearance.Name) -> Data? {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = self
        window.setContentSize(size)
        (view as? Backdrop)?.paints = true
        faces.compact.paints = true
        defer { faces.compact.paints = false }
        paint()
        view.layoutSubtreeIfNeeded()
        faces.update(size: view.bounds.size, adapts: adaptsToSize)
        if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
        textView.sizeToFit()
        scroll.tile()
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        (view as? Backdrop)?.paints = false
        return rep.representation(using: .png, properties: [:])
    }
}
