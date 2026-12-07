// The colours and the font of the SQL editor. The colours are DuckDB's own, the same values
// the terminal windows use (LauncherCore/DuckDBColors.swift is the one place they are
// defined): a keyword in the editor has the colour of a keyword at the prompt.
import AppKit
import LauncherCore
import Workbench
import DuckDBEngine

struct EditorTheme {
    let isDark: Bool
    let scheme: DuckDBColors.Scheme

    init(dark: Bool) {
        isDark = dark
        scheme = DuckDBColors.scheme(dark: dark)
    }

    init(appearance: NSAppearance) {
        self.init(dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: alpha)
    }

    var background: NSColor { EditorTheme.color(scheme.background) }
    var foreground: NSColor { EditorTheme.color(scheme.foreground) }
    var error: NSColor { EditorTheme.color(scheme.error) }

    /// The colour of a token; `nil` for plain text (the text colour, not painted).
    func color(_ role: SyntaxRole) -> NSColor? {
        switch role {
        case .plain: return nil
        case .keyword: return EditorTheme.color(scheme.keyword)
        case .string: return EditorTheme.color(scheme.string)
        case .number: return EditorTheme.color(scheme.number)
        case .comment: return EditorTheme.color(scheme.comment)
        case .function: return EditorTheme.color(scheme.function)
        }
    }

    // What the scheme has no value for is derived from it, so that it changes with it.

    /// The line the cursor is in: the text colour, very thin.
    var currentLine: NSColor { EditorTheme.color(scheme.foreground, alpha: isDark ? 0.07 : 0.05) }
    var lineNumber: NSColor { EditorTheme.color(scheme.comment, alpha: 0.75) }
    var currentLineNumber: NSColor { foreground }
    /// The bar in the gutter beside the statement that live preview and ⌘↩ apply to.
    var statementBar: NSColor { EditorTheme.color(scheme.keyword, alpha: isDark ? 0.75 : 0.6) }
    var statementBarBehindPart: NSColor { EditorTheme.color(scheme.keyword, alpha: isDark ? 0.32 : 0.25) }
    /// The piece of the bar beside the part of the statement that is previewed alone.
    var targetBar: NSColor { EditorTheme.color(scheme.keyword) }
    /// Behind the lines of the current statement, where the text has several.
    var statementBand: NSColor { EditorTheme.color(scheme.keyword, alpha: isDark ? 0.055 : 0.035) }
    /// Behind the part of the statement that is previewed alone, and behind the part the
    /// pointer offers.
    var targetedPart: NSColor { EditorTheme.color(scheme.keyword, alpha: isDark ? 0.16 : 0.10) }
    var offeredPart: NSColor { EditorTheme.color(scheme.keyword, alpha: isDark ? 0.12 : 0.07) }
    var gutterSeparator: NSColor { EditorTheme.color(scheme.foreground, alpha: isDark ? 0.10 : 0.08) }
    /// Behind a bracket and its partner.
    var bracketMatch: NSColor { EditorTheme.color(scheme.foreground, alpha: isDark ? 0.22 : 0.14) }
    var errorMessageBackground: NSColor { EditorTheme.color(scheme.error, alpha: isDark ? 0.16 : 0.10) }

    /// The colour of the icon of a kind of suggestion.
    func color(_ kind: SuggestionKind) -> NSColor {
        switch kind {
        case .keyword: return EditorTheme.color(scheme.keyword)
        case .function, .tableFunction: return EditorTheme.color(scheme.function)
        case .table, .view: return EditorTheme.color(scheme.prompt)
        case .column: return EditorTheme.color(scheme.number)
        case .schema: return EditorTheme.color(scheme.schemaName)
        case .database: return EditorTheme.color(scheme.databaseName)
        case .file, .directory: return EditorTheme.color(scheme.string)
        case .type, .setting, .pragma, .variable, .other: return EditorTheme.color(scheme.comment)
        }
    }

    /// The font of the settings: the chosen family if it is there, else the system's
    /// monospaced font. (The same rule as the terminal windows'.)
    static func font(_ settings: AppSettings) -> NSFont {
        let size = CGFloat(settings.fontSize)
        if let name = settings.fontName,
           let font = NSFont(name: name, size: size) ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

extension SuggestionKind {
    /// The SF Symbol of a kind of suggestion, and the word VoiceOver says for it.
    var symbolName: String {
        switch self {
        case .keyword: return "chevron.left.forwardslash.chevron.right"
        case .table: return "tablecells"
        case .view: return "eye"
        case .column: return "rectangle.split.3x1"
        case .function: return "function"
        case .tableFunction: return "tablecells.badge.ellipsis"
        case .type: return "textformat.abc"
        case .schema: return "square.stack.3d.up"
        case .database: return "cylinder"
        case .setting: return "gearshape"
        case .pragma: return "wrench.and.screwdriver"
        case .file: return "doc"
        case .directory: return "folder"
        case .variable: return "x.squareroot"
        case .other: return "curlybraces"
        }
    }

    var spokenName: String {
        switch self {
        case .tableFunction: return "table function"
        case .other: return "name"
        default: return rawValue
        }
    }
}
