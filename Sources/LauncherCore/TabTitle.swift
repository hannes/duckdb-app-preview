// What a window (and its tab) is called: the database DuckDB's prompt shows, and a number
// when two would otherwise be called the same.
//
// Where the name comes from. DuckDB 2.0.1's shell does not tell a terminal anything about
// itself (no title sequence; tools/shell has none), and its prompt cannot carry a hidden
// note for the app without changing the prompt for the person (a prompt is set with
// `.prompt`, which the app would have to run in the session, over the person's own). What
// it does is draw its prompt: by default `{setting:current_database_and_schema}` in the
// prompt's colour, then, in the plain text colour, " D " (shell.cpp, the default prompt).
// So the name is read off the line the cursor is on, and only when that line is exactly
// that: text in a colour of its own from the first column, then an uncoloured " D ". A
// prompt the person has changed, a continuation line, a line of a result, a prompt with
// colours switched off do not look like that, and then nothing is read: the window keeps
// the name it had, or its number.
import Foundation

public enum TabTitle {
    /// One character cell of a line of the terminal.
    public struct Cell: Equatable, Sendable {
        public var character: Character
        /// Drawn in a colour of its own, not the terminal's text colour.
        public var isColoured: Bool
        public init(_ character: Character, isColoured: Bool) {
            self.character = character
            self.isColoured = isColoured
        }
    }

    /// The longest name taken for one (DuckDB itself cuts its prompt at 50 characters).
    public static let longestName = 64

    /// The database (and schema, as DuckDB shows it: "memory", "sales", "sales.staging") in
    /// DuckDB's default prompt at the start of `line`; nil when the line is not that prompt.
    public static func databaseName(inPromptLine line: [Cell]) -> String? {
        // The end of the prompt: the first " D " whose three cells are not coloured.
        var end: Int?
        var index = 0
        while index + 2 < line.count {
            if line[index].character == " ", line[index + 1].character == "D", line[index + 2].character == " ",
               !line[index].isColoured, !line[index + 1].isColoured, !line[index + 2].isColoured {
                end = index
                break
            }
            index += 1
        }
        guard let end, end > 0, end <= longestName else { return nil }
        let cells = line[..<end]
        // From the first column, all of it in the prompt's colour (spaces between words have none).
        guard let first = cells.first, first.character != " ", cells.last?.character != " " else { return nil }
        for cell in cells {
            if cell.character == " " { continue }
            guard cell.isColoured else { return nil }
            guard cell.character.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f && !(0x80...0x9f).contains($0.value) }) else { return nil }
        }
        let name = String(cells.map(\.character))
        return name.isEmpty ? nil : name
    }

    /// A name that is too long for a tab, with its middle left out: "a_very_long…_name.db".
    public static func shortened(_ name: String, to limit: Int = 28) -> String {
        let characters = Array(name)
        guard characters.count > limit, limit >= 3 else { return name }
        let keep = limit - 1
        let head = (keep + 1) / 2
        let tail = keep - head
        return String(characters[..<head]) + "…" + String(characters[(characters.count - tail)...])
    }

    /// What a window is called before a number is added: the database's name, or "DuckDB"
    /// when none is known.
    public static func base(database: String?) -> String {
        guard let database, !database.isEmpty else { return "DuckDB" }
        return shortened(database)
    }

    /// "memory", "memory 2", "memory 3"; "(ended)" when DuckDB has ended and the window stays.
    public static func title(base: String, number: Int, ended: Bool = false) -> String {
        (number > 1 ? "\(base) \(number)" : base) + (ended ? " (ended)" : "")
    }
}

/// The numbers that tell windows of the same name apart. The first window called "memory" is
/// "memory", the next "memory 2", then "memory 3". A window keeps its number for as long as
/// it keeps its name, whatever is closed around it; a number that has become free goes to the
/// next window that needs one.
public struct TabNumbers<Window: Hashable> {
    private var assigned: [Window: (base: String, number: Int)] = [:]

    public init() {}

    /// The number of `window`, which is (now) called `base`.
    public mutating func number(for window: Window, base: String) -> Int {
        if let have = assigned[window], have.base == base { return have.number }
        let taken = Set(assigned.filter { $0.key != window && $0.value.base == base }.map(\.value.number))
        var number = 1
        while taken.contains(number) { number += 1 }
        assigned[window] = (base, number)
        return number
    }

    /// `window` has been closed: its number is free.
    public mutating func forget(_ window: Window) {
        assigned[window] = nil
    }
}
