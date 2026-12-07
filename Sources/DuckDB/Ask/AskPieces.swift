// The small native pieces an answer is drawn with: prose as labels (paragraphs, headings,
// lists, code blocks), SQL in the editor's colours, the services a window asks through.
// Stock AppKit throughout: text is text fields and stack views, no web view, no Markdown engine.
import AppKit
import Assistant
import DuckDBEngine
import LauncherCore
import Workbench

/// What the windows ask through: the assistant, the models, the documentation. One per
/// process. Without a runtime in the build there is none of it, and every window is the SQL
/// editor and the terminal, as before; `--mock-assistant` puts the scripted stand-in in
/// its place (for demonstrations and for driving the interface).
final class AskServices {
    static let mockArgument = "--mock-assistant"

    let assistant: Assistant?
    let library: ModelLibrary?
    let knowledge: KnowledgeSource?
    let settings: AskSettings
    /// A new window asks when a model is ready. Off (the session check, whose windows are
    /// driven through their editors): a new window is the SQL editor.
    var opensNewWindowsAsking = true
    /// The line the turns of all conversations stand in, of every window: the one model
    /// answers one of them at a time (Workbench: AskTurnLine.swift).
    let line = AskTurnLine()
    @MainActor private var made: ModelSetupModel?

    init(assistant: Assistant? = nil, library: ModelLibrary? = nil, knowledge: KnowledgeSource? = nil, settings: AskSettings = AskSettings()) {
        self.assistant = assistant
        self.library = library
        self.knowledge = knowledge
        self.settings = settings
    }

    static let none = AskServices()

    /// What the app starts with. THE PLACE FOR THE RUNTIME: when a real `Assistant` and
    /// `ModelLibrary` exist, they are made here, with `KnowledgePack` on the bundled pack file.
    /// The runtime (Sources/DuckDB/AssistantLlama/LlamaServices.swift) when its helper is in the build; else none.
    static let forApp: AskServices = CommandLine.arguments.contains(mockArgument) ? mock(MockAssistant.demo(pace: 0.02)) : (local() ?? none)

    static func mock(_ assistant: MockAssistant, settings: AskSettings = AskSettings()) -> AskServices {
        AskServices(assistant: assistant, library: assistant.library, knowledge: InMemoryKnowledgeSource(), settings: settings)
    }

    var isAvailable: Bool { assistant != nil && library != nil }

    /// The models and the choice among them: one for all windows.
    @MainActor var setup: ModelSetupModel? {
        if made == nil, let library {
            let setup = ModelSetupModel(library: library, settings: settings)
            setup.start()
            made = setup
        }
        return made
    }
}

@MainActor
enum AskTheme {
    /// The text size of a conversation: 14 points, the app's default for text.
    nonisolated static let textSize: CGFloat = 14
    nonisolated static let columnWidth: CGFloat = 780
    nonisolated static var codeFont: NSFont { NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular) }

    static func label(_ text: NSAttributedString, selectable: Bool = true) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = text
        field.isSelectable = selectable
        field.allowsEditingTextAttributes = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    static func attributed(_ inlines: [ProseInline], size: CGFloat = textSize, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph]
        for inline in inlines {
            switch inline {
            case .text(let text): out.append(NSAttributedString(string: text, attributes: base))
            case .bold(let text):
                var bold = base
                bold[.font] = NSFont.systemFont(ofSize: size, weight: .semibold)
                out.append(NSAttributedString(string: text, attributes: bold))
            case .code(let text):
                var code = base
                code[.font] = NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular)
                code[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.12)
                out.append(NSAttributedString(string: text, attributes: code))
            case .italic(let text):
                var italic = base
                italic[.font] = NSFontManager.shared.convert(NSFont.systemFont(ofSize: size, weight: weight), toHaveTrait: .italicFontMask)
                out.append(NSAttributedString(string: text, attributes: italic))
            case .link(let text, let destination):
                var link = base
                // (The destination as written; the view that shows it decides what a click does. A link's own colour,
                // not the text view's default: that one is underlined.)
                link[.link] = destination
                link[.foregroundColor] = NSColor.linkColor
                out.append(NSAttributedString(string: text, attributes: link))
            case .citation(_, let number):
                var mark = base
                mark[.font] = NSFont.systemFont(ofSize: size - 4, weight: .medium)
                mark[.foregroundColor] = NSColor.controlAccentColor
                mark[.baselineOffset] = 5
                out.append(NSAttributedString(string: " \(number)", attributes: mark))
            }
        }
        return out
    }

    /// SQL in the editor's colours (DuckDB's scheme, by the roles of its tokens).
    static func sql(_ text: String, syntax: SQLSyntax, appearance: NSAppearance, font: NSFont = codeFont) -> NSAttributedString {
        let theme = EditorTheme(appearance: appearance)
        let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: theme.foreground])
        for run in SyntaxColoring.runs(in: SyntaxSnapshot(text: text, syntax: syntax)) {
            if let color = theme.color(run.role), NSMaxRange(run.range) <= out.length { out.addAttribute(.foregroundColor, value: color, range: run.range) }
        }
        return out
    }

    static func smallButton(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11.5)
        if let symbol {
            button.image = WorkbenchTheme.symbol(symbol, title, size: 10.5)
            button.imagePosition = .imageLeading
        }
        return button
    }

    /// A question to go on with: a line that asks when it is clicked. The ONE control for it,
    /// under an answer (AskTurnView) and on the start page (AskStartPageView), so that the two stay alike.
    static func suggestionButton(_ text: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton(title: " " + text, target: target, action: action)
        button.isBordered = false
        button.image = WorkbenchTheme.symbol("arrow.turn.down.right", "Ask", size: 10, weight: .medium)
        button.imagePosition = .imageLeading
        button.contentTintColor = .controlAccentColor
        button.font = .systemFont(ofSize: AskTheme.textSize - 1)
        button.toolTip = "Ask this"
        button.setAccessibilityLabel("Ask: " + text)
        return button
    }
    /// Between two of them, one under the other.
    nonisolated static let suggestionSpacing: CGFloat = 3

    static func stack(_ views: [NSView] = [], vertical: Bool = true, spacing: CGFloat = 8, alignment: NSLayoutConstraint.Attribute? = nil) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = vertical ? .vertical : .horizontal
        stack.spacing = spacing
        stack.distribution = .fill
        stack.alignment = alignment ?? (vertical ? .leading : .firstBaseline)
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }
}

/// A block of code or SQL: the editor's background, rounded, with the text selectable.
@MainActor
final class CodeBoxView: NSView {
    private let label = AskTheme.label(NSAttributedString())
    private var text = ""
    private var isSQL = false
    private var asWritten = false
    private let syntax: SQLSyntax?

    init(syntax: SQLSyntax?) {
        self.syntax = syntax
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        label.pin(to: self, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter asWritten: SQL keeps its lines as they are (a page of the help); else it is laid out as the editor would.
    func show(_ text: String, isSQL: Bool, asWritten: Bool = false) {
        self.text = text
        self.isSQL = isSQL
        self.asWritten = asWritten
        paint()
    }

    private func paint() {
        let theme = EditorTheme(appearance: effectiveAppearance)
        layer?.backgroundColor = theme.background.cgColor
        if isSQL, let syntax {
            // Laid out as the SQL editor lays it out; `text` stays the statement as written (Copy, Open in SQL Editor).
            label.attributedStringValue = AskTheme.sql(asWritten ? text : AskSQLDisplay.shared.text(text, syntax: syntax), syntax: syntax, appearance: effectiveAppearance)
        } else {
            label.attributedStringValue = NSAttributedString(string: text, attributes: [.font: AskTheme.codeFont, .foregroundColor: theme.foreground])
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }
}

/// Prose: the blocks of `AnswerText.blocks` as native text, one under the other.
@MainActor
final class ProseView: NSStackView {
    private let syntax: SQLSyntax?
    private var shown: [ProseBlock] = []

    init(syntax: SQLSyntax?) {
        self.syntax = syntax
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 9
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ blocks: [ProseBlock]) {
        guard blocks != shown else { return }
        // While an answer arrives only its last block changes: the ones before it stay as they are.
        let same = zip(blocks, shown).prefix { $0 == $1 }.count
        let keep = min(same, arrangedSubviews.count)
        for view in arrangedSubviews.dropFirst(keep) { removeArrangedSubview(view); view.removeFromSuperview() }
        for block in blocks.dropFirst(keep) {
            let view = make(block)
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        shown = blocks
    }

    private func make(_ block: ProseBlock) -> NSView {
        switch block {
        case .paragraph(let inlines): return AskTheme.label(AskTheme.attributed(inlines))
        case .heading(let level, let inlines): return AskTheme.label(AskTheme.attributed(inlines, size: level == 1 ? 17 : 15, weight: .semibold))
        case .code(let language, let text):
            let box = CodeBoxView(syntax: syntax)
            // (An example the model wrote as a bare SELECT * FROM is drawn FROM-first, like the statements it runs.)
            box.show(AskSQL.idiomaticBlock(text, language: language, syntax: syntax), isSQL: language?.lowercased() != "text" && language?.lowercased() != "sh")
            return box
        case .list(let ordered, let items, let start):
            let rows = items.enumerated().map { index, item -> NSView in
                let bullet = WorkbenchTheme.label(ordered ? "\(index + start)." : "•", size: AskTheme.textSize, color: .secondaryLabelColor)
                bullet.alignment = .right
                bullet.widthAnchor.constraint(equalToConstant: ordered ? 22 : 14).isActive = true
                return AskTheme.stack([bullet, AskTheme.label(AskTheme.attributed(item))], vertical: false, spacing: 6)
            }
            return AskTheme.stack(rows, spacing: 4)
        case .table(let table): return TypedTableView(table)
        }
    }
}

/// A rounded box with a hairline border, for results and proposals.
@MainActor
final class CardView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        paint()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.5).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }
}

/// A view whose origin is at the top: the conversation grows downwards.
final class AskFlippedView: NSView {
    override var isFlipped: Bool { true }
}
