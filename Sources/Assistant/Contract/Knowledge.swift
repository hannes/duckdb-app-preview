// What the model knows beyond its weights: a short brief that is always in the prompt, and
// the documentation, which it looks things up in through two of the app's tools. Both are
// the app's, bundled and versioned with it, and read offline.
import Foundation

/// A piece of the documentation: a section of a page, short enough to hand to a small model.
public struct DocPassage: Sendable, Equatable, Codable, Identifiable {
    /// Stable within a pack: "csv/options". What `{{doc:...}}` and `read_documentation` name.
    public var id: String
    /// The page ("Reading CSV Files").
    public var title: String
    /// The section within it ("Options"); empty for a page's opening.
    public var section: String
    /// The passage. From `search`: an excerpt around what matched. From `read`: all of it.
    public var text: String
    /// The page on the web, for "Open in Browser"; the app never fetches it.
    public var url: String?
    /// "sql", "formats", "extensions", "changes": for a filter and an icon.
    public var topic: String

    public init(id: String, title: String, section: String = "", text: String, url: String? = nil, topic: String = "") {
        self.id = id
        self.title = title
        self.section = section
        self.text = text
        self.url = url
        self.topic = topic
    }

    /// "Reading CSV Files › Options".
    public var heading: String { section.isEmpty ? title : "\(title) › \(section)" }
}

/// Which documentation this is.
public struct KnowledgePackInfo: Sendable, Equatable, Codable {
    /// The DuckDB version the pack describes ("2.0.1"): it must be the bundled one's.
    public var duckdbVersion: String
    /// When it was built, and from which state of the sources (a commit, a date).
    public var builtAt: String
    public var source: String
    /// The licence of the texts and the attribution it asks for, shown with every passage.
    public var licence: String
    public var passageCount: Int
    public init(duckdbVersion: String, builtAt: String = "", source: String = "", licence: String = "", passageCount: Int = 0) {
        self.duckdbVersion = duckdbVersion
        self.builtAt = builtAt
        self.source = source
        self.licence = licence
        self.passageCount = passageCount
    }
}

/// The documentation, searched on this Mac. The app implements it (a DuckDB file searched
/// through the engine: `KnowledgePack` in Workbench) and offers it to the model as the tools
/// `search_documentation` and `read_documentation`; a runtime never sees this protocol.
public protocol KnowledgeSource: Sendable {
    func info() async -> KnowledgePackInfo?
    /// The passages that fit best, best first, each with an excerpt of at most
    /// `excerptCharacters` characters. Empty when nothing fits.
    func search(_ query: String, limit: Int, excerptCharacters: Int) async -> [DocPassage]
    /// One passage whole; `nil` when the pack has none of that id.
    func read(_ id: String) async -> DocPassage?
}

/// The instructions that are in every prompt. Small models have small contexts, so the brief
/// has a budget: it is made of sections in order of importance, and the ones that do not fit
/// are left out from the end (the model can still look them up in the documentation).
public struct SystemBrief: Sendable, Equatable {
    public struct Section: Sendable, Equatable {
        public var title: String
        public var text: String
        public init(_ title: String, _ text: String) {
            self.title = title
            self.text = text
        }
    }
    public var sections: [Section]
    public init(sections: [Section]) { self.sections = sections }

    /// About four characters to a token for English and SQL: an estimate that errs high for
    /// prose and low for punctuation-heavy SQL. A runtime that can count counts itself.
    public static func estimatedTokens(_ text: String) -> Int { (text.utf8.count + 3) / 4 }

    /// The brief within `tokens`: as many sections as fit, from the first. The first section
    /// is always there, cut at a line end if it must be.
    public func text(fittingTokens tokens: Int) -> String {
        var out = ""
        for (index, section) in sections.enumerated() {
            let piece = (index == 0 ? "" : "\n\n") + "## " + section.title + "\n" + section.text
            if Self.estimatedTokens(out + piece) <= tokens {
                out += piece
            } else if index == 0 {
                var lines = piece.split(separator: "\n", omittingEmptySubsequences: false)
                while lines.count > 1, Self.estimatedTokens(lines.joined(separator: "\n")) > tokens { lines.removeLast() }
                out = lines.joined(separator: "\n")
                break
            } else {
                break
            }
        }
        return out
    }

    public var estimatedTokens: Int { Self.estimatedTokens(text(fittingTokens: .max)) }

    /// The budget for a model: a sixth of its context, between 300 and 1,500 tokens.
    public static func budget(forContextTokens context: Int) -> Int { min(1_500, max(300, context / 6)) }
}

public extension SystemBrief {
    /// The brief the app ships. Sections in order of importance: what to do and how to
    /// answer first (never cut), then the dialect, then file formats, then what changed in 2.0.
    static let standard = SystemBrief(sections: [
        Section("Your job", """
            You are a careful data analyst working on this person's Mac. You answer questions about their data in plain language.
            Look before you speak: use the tools to see which tables and files there are, what their columns are and what the values look like. Never guess a table or column name.
            You can only read. To change anything (create, insert, update, delete, attach, install, export), call propose_statement: the person decides and runs it.
            When a query fails, read the error, fix the query and try again.
            Answer briefly and concretely, numbers with their units. To show rows, write {{result:ID}} on a line of its own where the table belongs, with the ID the tool gave (r1, r2, ...); {{result:ID|value}} shows a single number. Do not copy rows into your text.
            When the documentation told you something, cite it as {{doc:ID}}. If you are not sure, say so. You may answer without any query when the question needs none.
            Format: short paragraphs, "-" lists, `code` for names, fenced blocks for SQL.
            """),
        Section("DuckDB SQL in brief", """
            FROM tbl is a whole query; SELECT * EXCLUDE (a) and COLUMNS('regex') pick columns; GROUP BY ALL and ORDER BY ALL infer keys.
            Files are tables: FROM 'file.csv', FROM 'data/*.parquet', read_csv, read_parquet, read_json (options by name: read_csv('f.csv', delim = ';', header = true)).
            DESCRIBE tbl lists columns; SUMMARIZE tbl profiles them (min, max, approx_unique, null_percentage).
            Strings in 'single quotes', identifiers in "double quotes". Casts: x::INTEGER, TRY_CAST(x AS DATE). date_trunc('month', ts), strftime(ts, '%Y-%m'), ts + INTERVAL 1 DAY.
            Aggregates take FILTER (WHERE ...); QUALIFY filters window functions; arg_max(x, y); list() and string_agg(); count(DISTINCT x); approx_count_distinct.
            Lists: [1, 2], list_transform(l, lambda x: x + 1), unnest(l). Structs: {'a': 1}, s.a. JSON: j->>'$.key'.
            Joins: USING (key); ASOF JOIN for the nearest earlier row; anti join with WHERE NOT EXISTS.
            """),
        Section("Data formats", """
            CSV: read_csv detects delimiter, header and types from a sample; override with delim, header, columns, dateformat, ignore_errors; sniff_csv('f') shows what was detected.
            Parquet: columnar, typed, compressed; only the columns and row groups a query needs are read; parquet_schema('f') and parquet_metadata('f') describe a file.
            JSON: read_json reads arrays and newline-delimited objects; nested values become STRUCT and LIST.
            Excel: read_xlsx('f.xlsx', sheet = 'Sheet1') (excel extension). Iceberg, Delta and DuckLake tables: iceberg_scan, delta_scan, ATTACH 'ducklake:...' (their extensions).
            """),
        Section("Changed in DuckDB 2.0", """
            Lambdas are written lambda x: x + 1 (the arrow form x -> x + 1 fails). // and % by zero raise an error (1 / 0 is inf); wrap in TRY(...) for NULL. The ~ operator matches anywhere in the string, like regexp_matches; anchor with ^ and $.
            Variables: SET VARIABLE v = 1, then $v. INSTALL AND LOAD spatial; in one statement. NULL without a cast has the type "NULL": write NULL::INTEGER.
            """),
    ])
}
