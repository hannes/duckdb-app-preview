// The colours of the app's windows: DuckDB's own. This file is the one place they are defined.
//
// Where they come from (ThirdParty/duckdb-colors/README.md has the same list with links):
//
// 1. The syntax highlighting of code blocks on duckdb.org: duckdb/duckdb-web,
//    _sass/base/_syntax_highlighting.scss, with the code box backgrounds and text colours from
//    _sass/abstracts/_variables.scss (--doc-codebox-background-color: --grey-95 #f2f2f2 light,
//    --grey-10 #1a1a1a dark; --main-text-primary-color), at commit
//    677193415190231c328302f13034ff5bb7a35a14 (25 November 2026). The design manual on
//    duckdb.org/design/manual shows the same values. These are the hex values below.
//
// 2. What the DuckDB 2.0.1 shell itself emits: duckdb/duckdb, tools/shell/shell_highlight.cpp
//    at tag v2.0.1 (8d78114e90a53823803660bf821f6073ac87da8c), and the bytes of the real CLI
//    on a pseudo-terminal. It has three sets of colours (`.highlight_mode`):
//      - dark and light: 256-colour indexes (ESC [ 38;5;N m), keywords in bold. It picks one
//        at start by asking the terminal for its background colour (ESC ] 11 ; ?), which the
//        window answers; `-dark-mode`/`-light-mode` and COLORFGBG override that.
//      - mixed, when it cannot tell: the basic ANSI colours (green keywords, yellow constants,
//        red errors).
//      - in all three, "gray" (ANSI bright black, ESC [ 90 m) for comments, table borders,
//        column types, NULL, the footer and the start-up hint.
//
// The two sources agree on some colours (keyword on light: #005fff; string on dark: #ffd700)
// and differ on others (a number on light is #870087 in the shell, #d700af on the website).
// The rule: the window should look like the website's code blocks. So each colour
// index the shell uses for a kind of token is shown with the website's colour for that kind,
// in the window's appearance, whichever of its sets the shell picked. The window tells its
// terminal emulation so with OSC 4 sequences (`indexedSequences`), nothing is passed to the
// CLI and no file of the user's is touched; what a user sets with `.highlight_colors` in
// ~/.duckdbrc uses other indexes and is shown as xterm has them.
import Foundation

public enum DuckDBColors {
    /// The colours of one appearance, as 0xRRGGBB.
    public struct Scheme: Equatable, Sendable {
        /// The background of a code box on duckdb.org.
        public let background: UInt32
        /// Plain text (identifiers, punctuation, results).
        public let foreground: UInt32
        public let comment: UInt32
        public let keyword: UInt32
        public let string: UInt32
        public let number: UInt32
        /// Function names on the website; the shell has no such token. It is the window's green.
        public let function: UInt32
        public let prompt: UInt32
        /// The website's red (placeholders); the shell's errors are shown in it.
        public let error: UInt32
        /// No counterpart on the website: the shell's own colours for names in `.tables`,
        /// with their xterm values (schema: 25 light, 39 dark; database: 172 dark).
        public let schemaName: UInt32
        public let databaseName: UInt32
        /// The sixteen ANSI colours: black, red, green, yellow, blue, magenta, cyan, white,
        /// then the bright eight. The slots the shell uses carry the website's colours (red
        /// = error, green = function, yellow = string, blue = keyword, magenta = number,
        /// bright black = comment: so the shell's "mixed" set shows constants and errors as
        /// the website does, and keywords in the website's green); the others are chosen to
        /// read on the background, for whatever else runs in the window.
        public let ansi: [UInt32]
    }

    public static let light = Scheme(
        background: 0xF2F2F2, foreground: 0x0D0D0D, comment: 0x626262, keyword: 0x005FFF, string: 0x875F00, number: 0xD700AF,
        function: 0x008700, prompt: 0xE15300, error: 0xD70000, schemaName: 0x005FAF, databaseName: 0xE15300,
        ansi: [0x0D0D0D, 0xD70000, 0x008700, 0x875F00, 0x005FFF, 0xD700AF, 0x007F8A, 0x6E6E6E,
               0x626262, 0xAF0000, 0x006B00, 0x6B4C00, 0x0047C2, 0xA80089, 0x00646D, 0x8A8A8A])

    public static let dark = Scheme(
        background: 0x1A1A1A, foreground: 0xF2F2F2, comment: 0x888888, keyword: 0x5FAFFF, string: 0xFFD700, number: 0xFF00FF,
        function: 0x00AF00, prompt: 0xE15300, error: 0xFF6A6A, schemaName: 0x00AFFF, databaseName: 0xD78700,
        ansi: [0x3D3D3D, 0xFF6A6A, 0x00AF00, 0xFFD700, 0x5FAFFF, 0xFF00FF, 0x39C5CF, 0xC8C8C8,
               0x888888, 0xFF9A9A, 0x5FD75F, 0xFFE75F, 0x8FC7FF, 0xFF7FFF, 0x7FE1E9, 0xF2F2F2])

    public static func scheme(dark isDark: Bool) -> Scheme { isDark ? dark : light }

    /// The kinds of token the shell colours by 256-colour index.
    public enum Token: CaseIterable, Sendable {
        case keyword, string, number, prompt, error, schemaName, databaseName

        /// The indexes the DuckDB 2.0.1 shell uses for it: in its light set and in its dark set
        /// (shell_highlight.cpp, ToggleMode: DODGERBLUE2/DODGERBLUE1, ORANGE4/GOLD1,
        /// DARKMAGENTA/ORCHID2, DARKORANGE4/DARKORANGE, RED3/INDIANRED3, DEEPSKYBLUE6/
        /// DEEPSKYBLUE1, DARKORANGE4/ORANGE3; the numbers are what the real CLI prints).
        public var shellIndexes: (light: Int, dark: Int) {
            switch self {
            case .keyword: return (27, 33)
            case .string: return (58, 220)
            case .number: return (90, 212)
            case .prompt: return (166, 208)
            case .error: return (124, 203)
            case .schemaName: return (25, 39)
            case .databaseName: return (166, 172)      // on light the same index as the prompt
            }
        }

        public func color(in scheme: Scheme) -> UInt32 {
            switch self {
            case .keyword: return scheme.keyword
            case .string: return scheme.string
            case .number: return scheme.number
            case .prompt: return scheme.prompt
            case .error: return scheme.error
            case .schemaName: return scheme.schemaName
            case .databaseName: return scheme.databaseName
            }
        }
    }

    /// Every colour index the shell uses, in either of its sets.
    public static var shellIndexes: Set<Int> {
        Set(Token.allCases.flatMap { [$0.shellIndexes.light, $0.shellIndexes.dark] })
    }

    /// Colour index -> the colour a window of that appearance shows it in. Both of the
    /// shell's sets are covered, so a session that picked its set before the appearance
    /// changed looks the same as one started afterwards, and the scrollback changes with the
    /// window. (Where two tokens share an index, the first in `Token.allCases` decides.)
    public static func indexedColors(dark isDark: Bool) -> [Int: UInt32] {
        let scheme = scheme(dark: isDark)
        var result: [Int: UInt32] = [:]
        for token in Token.allCases {
            for index in [token.shellIndexes.light, token.shellIndexes.dark] where result[index] == nil {
                result[index] = token.color(in: scheme)
            }
        }
        return result
    }

    /// The escape sequences (OSC 4) that tell a terminal emulator to show those indexes so.
    public static func indexedSequences(dark isDark: Bool) -> String {
        indexedColors(dark: isDark).sorted { $0.key < $1.key }.map { index, rgb in
            String(format: "\u{1b}]4;%d;rgb:%02x/%02x/%02x\u{07}", index, (rgb >> 16) & 0xff, (rgb >> 8) & 0xff, rgb & 0xff)
        }.joined()
    }

    /// The colour of index 16...255 as xterm has it (a 6 x 6 x 6 cube, then 24 greys): what
    /// every index the shell does not use is shown as.
    public static func xterm(_ index: Int) -> UInt32? {
        let levels: [UInt32] = [0, 95, 135, 175, 215, 255]
        switch index {
        case 16...231:
            let n = index - 16
            return levels[n / 36] << 16 | levels[(n / 6) % 6] << 8 | levels[n % 6]
        case 232...255:
            let grey = UInt32(8 + 10 * (index - 232))
            return grey << 16 | grey << 8 | grey
        default:
            return nil
        }
    }
}
