// A small documentation pack for tests, the mock and the pictures: a dozen passages written
// for this purpose (they summarise how DuckDB 2.0 behaves; they are not copies of pages of
// duckdb.org). The real pack is built from the documentation by scripts/build-knowledge-pack.sh.
import Foundation

public enum SamplePack {
    public static let info = KnowledgePackInfo(duckdbVersion: "2.0.1", builtAt: "2026-11-27", source: "sample pack written for the app's tests",
                                               licence: "Sample texts, part of the app's sources.", passageCount: passages.count)

    private static func doc(_ id: String, _ title: String, _ section: String, _ topic: String, _ text: String) -> DocPassage {
        DocPassage(id: id, title: title, section: section, text: text, url: "https://duckdb.org/docs/2.0/", topic: topic)
    }

    public static let passages: [DocPassage] = [
        doc("csv/overview", "Reading CSV Files", "", "formats",
            "A CSV file can be queried like a table: FROM 'file.csv'. DuckDB looks at a sample of the file and detects the delimiter, the quote character, whether there is a header row, and the type of every column. read_csv('file.csv') does the same and takes options. Several files are read together with a pattern such as 'data/*.csv'; with union_by_name = true columns are matched by name."),
        doc("csv/options", "Reading CSV Files", "Options", "formats",
            "Options of read_csv are given by name: delim = ';' sets the delimiter, header = true says the first row holds names, columns = {'id': 'INTEGER', 'name': 'VARCHAR'} fixes names and types, dateformat = '%d.%m.%Y' and timestampformat parse dates, decimal_separator = ',' reads decimal commas, ignore_errors = true skips rows that do not fit, filename = true adds the file's name as a column. sniff_csv('file.csv') shows what was detected."),
        doc("parquet/overview", "Reading Parquet Files", "", "formats",
            "Parquet is a columnar file format with types and compression. FROM 'file.parquet' reads it; only the columns a query uses and the row groups its filters allow are read, so queries on large files are fast. parquet_schema('file.parquet') lists the columns and types, parquet_metadata('file.parquet') the row groups with their sizes and statistics. hive_partitioning = true turns directories like year=2026 into columns."),
        doc("json/overview", "Reading JSON Files", "", "formats",
            "read_json('file.json') reads a JSON array of objects or newline-delimited JSON; the format is detected. Objects become STRUCT columns and arrays become LIST columns. A field is reached with dots (payload.user.id) and a list is turned into rows with unnest(list). A JSON value kept as text is queried with json ->> '$.key'."),
        doc("excel/overview", "Reading Excel Files", "", "formats",
            "The excel extension reads .xlsx files: FROM read_xlsx('file.xlsx', sheet = 'Sheet1'). header = true takes names from the first row, range = 'A1:D100' reads part of a sheet, all_varchar = true reads every cell as text. Older .xls files are not read."),
        doc("lakehouse/overview", "Iceberg, Delta and DuckLake", "", "formats",
            "Table formats keep many Parquet files together with metadata that says which files make up the table. iceberg_scan('path') reads an Iceberg table and delta_scan('path') a Delta table; each needs its extension. DuckLake keeps the metadata in a database: ATTACH 'ducklake:metadata.ducklake' AS lake, then its tables are queried like any others."),
        doc("sql/friendly", "Friendly SQL", "", "sql",
            "DuckDB accepts shorter forms of common queries. FROM tbl is SELECT * FROM tbl. GROUP BY ALL groups by every column that is not aggregated; ORDER BY ALL sorts by every column. SELECT * EXCLUDE (col) leaves columns out, SELECT * REPLACE (expr AS col) changes one, COLUMNS('regex') picks columns by name. QUALIFY filters on window functions. Aggregates take FILTER (WHERE ...)."),
        doc("sql/summarize", "DESCRIBE and SUMMARIZE", "", "sql",
            "DESCRIBE tbl lists the columns of a table, view or query with their types. SUMMARIZE tbl computes, for every column, the minimum and maximum, the approximate number of distinct values, the average and standard deviation of numbers, quartiles, and the percentage of NULLs. Both work on files: SUMMARIZE FROM 'file.parquet'."),
        doc("sql/dates", "Dates and Times", "", "sql",
            "date_trunc('month', ts) cuts a timestamp to the start of its month. strftime(ts, '%Y-%m') formats it, strptime(text, '%d.%m.%Y') parses text. Intervals are added with ts + INTERVAL 1 DAY; date_diff('day', a, b) counts boundaries between two dates. A cast such as text::DATE fails on text that is no date; TRY_CAST gives NULL instead."),
        doc("sql/joins", "Joins", "", "sql",
            "Tables are joined with JOIN ... ON a condition or USING (column) when the column has the same name in both. LEFT JOIN keeps rows without a partner. ASOF JOIN pairs each row with the nearest earlier row of the other table, for prices or readings over time. To find rows without a partner, use WHERE NOT EXISTS or an anti join."),
        doc("changes/2.0", "What Changed in DuckDB 2.0", "", "changes",
            "Lambda functions are written lambda x: x + 1; the arrow form x -> x + 1 is an error. The operators // and % raise an error on division by zero, while 1 / 0 is inf. The ~ operator matches anywhere in the text, like regexp_matches. A NULL without a cast has the type \"NULL\". Variables are read as $name. INSTALL AND LOAD name installs and loads an extension in one statement. Files written by 2.0 are not opened by 1.x."),
        doc("extensions/overview", "Extensions", "", "extensions",
            "Extensions add functions, file formats and types. Core extensions such as httpfs, json, parquet and icu load by themselves when a query needs them. Others are installed first: INSTALL spatial; LOAD spatial; or INSTALL AND LOAD spatial. duckdb_extensions() lists what is installed and loaded."),
    ]
}

/// The documentation as a list in memory, searched by counting matching words: what the mock
/// and the tests of the conversation use, and the fallback where no pack file is installed.
public struct InMemoryKnowledgeSource: KnowledgeSource {
    public var passages: [DocPassage]
    public var packInfo: KnowledgePackInfo

    public init(passages: [DocPassage] = SamplePack.passages, info: KnowledgePackInfo = SamplePack.info) {
        self.passages = passages
        packInfo = info
    }

    public func info() async -> KnowledgePackInfo? { packInfo }

    public static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init).filter { $0.count > 1 }
    }

    /// An excerpt of at most `limit` characters around the first word of `words` that occurs.
    public static func excerpt(of text: String, around words: [String], limit: Int) -> String {
        guard text.count > limit else { return text }
        let lower = text.lowercased()
        let hit = words.compactMap { lower.range(of: $0)?.lowerBound }.min() ?? lower.startIndex
        let offset = lower.distance(from: lower.startIndex, to: hit)
        let start = max(0, min(offset - limit / 4, text.count - limit))
        let piece = text.dropFirst(start).prefix(limit)
        return (start > 0 ? "…" : "") + piece + (start + limit < text.count ? "…" : "")
    }

    public func search(_ query: String, limit: Int, excerptCharacters: Int) async -> [DocPassage] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        let scored = passages.enumerated().compactMap { index, passage -> (Int, Int, DocPassage)? in
            let title = Set(Self.words(passage.title + " " + passage.section + " " + passage.id)), body = Set(Self.words(passage.text))
            let score = words.reduce(0) { $0 + (title.contains($1) ? 3 : 0) + (body.contains($1) ? 1 : 0) }
            return score > 0 ? (score, index, passage) : nil
        }
        return scored.sorted { ($0.0, -$0.1) > ($1.0, -$1.1) }.prefix(limit).map { _, _, passage in
            var short = passage
            short.text = Self.excerpt(of: passage.text, around: words, limit: excerptCharacters)
            return short
        }
    }

    public func read(_ id: String) async -> DocPassage? { passages.first { $0.id == id } }
}
