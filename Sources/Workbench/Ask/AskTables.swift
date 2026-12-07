// Files of one folder that differ in their columns are different tables, not parts of one. DuckDB reads a pattern
// over them all the same: by position when the first columns line up, by name with union_by_name, and without an
// error. Seen on a folder of two Parquet files that hold the same rows under other column names and spellings: the
// model read '<folder>/*.parquet' for "which is the heaviest?", and every group stood in the answer twice.
//
// Said twice, both times only where it is so:
// - with the columns of a folder the question names (`AskTools.columnFacts`): one line that names the files and says
//   that a pattern would mix them. A series of files with the same columns keeps its "all of that kind";
// - under the result (or the error) of a statement that reads such a pattern (`AskTools.mixedWords`), once a turn.
import DuckDBEngine
import Foundation

public enum AskTables {
    /// A data file (or a series of them, by its pattern) and the names of its columns.
    public struct File: Equatable, Sendable {
        public var name: String
        public var columns: [String]
        public init(name: String, columns: [String]) { self.name = name; self.columns = columns }
    }

    /// Under a pattern that matches more files than this, only the first of each kind of name is looked at.
    static let mostFiles = 8
    /// The most files a line names.
    static let mostNames = 4

    /// What a pattern ends in that reads files like this one: "parquet", "csv", "csv.gz".
    static func ending(of name: String) -> String {
        let parts = name.lowercased().split(separator: ".").map(String.init)
        guard parts.count > 1, let last = parts.last else { return "" }
        return AskFileFacts.compressions[last] != nil && parts.count > 2 ? parts.suffix(2).joined(separator: ".") : last
    }

    /// The first file of each set of column names, in the order given. One file: all of them have the same columns.
    static func different(_ files: [File]) -> [File] {
        var seen: [Set<String>] = [], found: [File] = []
        for file in files {
            let names = Set(file.columns.map { $0.lowercased() })
            if !seen.contains(names) { seen.append(names); found.append(file) }
        }
        return found
    }

    /// The line for the files of one folder as they were described (a series by its pattern and its first file's columns):
    /// one for each format in which the columns differ; none when they are the same.
    public static func lines(for files: [File]) -> [String] {
        var endings: [String] = []
        for file in files where !endings.contains(ending(of: file.name)) { endings.append(ending(of: file.name)) }
        return endings.compactMap { ending in
            let tables = different(files.filter { self.ending(of: $0.name) == ending }).map(\.name)
            guard tables.count >= 2, !ending.isEmpty else { return nil }
            let named = tables.count > mostNames ? tables.prefix(mostNames).joined(separator: ", ") + ", …"
                : tables.dropLast().joined(separator: ", ") + " and " + tables[tables.count - 1]
            return "\(named) have different columns: they are separate tables. Read the one that holds what is asked by its name; a pattern such as *.\(ending) would mix them."
        }
    }

    /// The note under a statement that read `files` files as one table; `names`: one file of each set of columns.
    public static func note(files: Int, names: [String]) -> String {
        "this pattern reads \(files) files with different columns as one table (" + names.prefix(mostNames).joined(separator: ", ") + (names.count > mostNames ? ", …" : "")
            + "): rows of different tables are mixed. Read one file by its name."
    }

    /// Functions that list files or read what is written about them, not their rows.
    static let listing: Set<String> = ["glob", "read_blob", "read_text", "parquet_file_metadata", "parquet_metadata", "parquet_schema", "parquet_kv_metadata", "parquet_bloom_probe"]

    /// The local patterns of data files (`*.parquet`, `**/*.csv`) whose rows a statement reads as one table, from the
    /// root. By DuckDB's tokens: only what stands in a string literal is a path. None when the statement only lists
    /// the files, or uses `filename` as a column (it tells the files apart itself).
    public static func patterns(in sql: String, syntax: SQLSyntax, home: String) -> [String] {
        let text = sql as NSString
        let tokens = syntax.tokens(in: sql).filter { $0.kind != .comment }
        let words = tokens.map { text.substring(with: NSRange($0.range)) }
        for (index, token) in tokens.enumerated() where token.kind != .string && words[index].lowercased() == "filename" {
            let next = index + 1 < words.count ? words[index + 1] : ""
            if next != "=" && next != ":=" { return [] }
        }
        var found: [String] = []
        for (index, token) in tokens.enumerated() where token.kind == .string {
            let word = words[index]
            guard word.count >= 2, word.hasPrefix("'"), word.hasSuffix("'") else { continue }
            let written = String(word.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            guard AskSplitRead.isPattern(written), !written.contains("://") else { continue }
            let path = AskSplitRead.expanded(written, home: home)
            guard path.hasPrefix("/"), [.csv, .parquet, .json].contains(AskFileFacts.kind(ofName: (path as NSString).lastPathComponent).kind) else { continue }
            if index >= 2, words[index - 1].hasSuffix("("), listing.contains(words[index - 2].lowercased()) { continue }
            if !found.contains(path) { found.append(path) }
        }
        return found
    }

    /// Of many files, the first of each kind of name (the digits taken out, as a folder's files are grouped).
    static func firstOfEachKind(_ paths: [String]) -> [String] {
        var kinds: Set<String> = []
        return paths.filter { kinds.insert(($0 as NSString).lastPathComponent.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression)).inserted }
    }
}
