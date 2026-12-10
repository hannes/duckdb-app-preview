// The app's part of the fixed pipeline (Assistant/Contract/SQL.swift): what the model is
// told about the data before it writes a statement, whether a statement binds, whether it
// only reads, and running it. All on the engine's contract, on the conversation's own session.
import Assistant
import DuckDBEngine
import Foundation

extension AskTools: StatementBinder {
    /// Step 3: DuckDB's verdict on a draft, without running anything (`Session.check`: the
    /// statement is parsed, and bound where binding cannot reach outside).
    public func bindingError(of sql: String) async -> String? {
        let statements = syntax.statements(in: sql)
        if statements.isEmpty { return "There is no statement." }
        if statements.count > 1 { return "Write exactly one statement, not \(statements.count)." }
        guard let session else { return syntax.syntaxError(in: sql)?.message }
        switch await session.check(sql, policy: policy) {
        case .invalid(let error):
            noteBindingError(error)
            return AskSQL.words(for: error, in: sql)
        case .empty: return "There is no statement."
        case .valid: return nil
        }
    }

    /// Whether the app runs a statement by itself: one query that passes the preview's text
    /// rules (no function with effects, no server, no remote listing) AND that DuckDB bound
    /// under them (`check` only parses what could reach outside or run something: that is
    /// not known to be a pure read, and waits for the person). Everything else is shown with
    /// a Run button.
    public func isRead(_ sql: String) async -> Bool {
        guard let session, policy.refusal(of: sql, syntax: syntax) == nil, !session.isInTransaction else { return false }
        guard case .valid(let kind, let columns) = await session.check(sql, policy: policy) else { return false }
        return kind == .select && !columns.isEmpty
    }

    /// Step 4: the real run, with progress; `interrupt()` cancels it.
    public func run(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome? {
        guard let session else { return nil }
        // A cancel can arrive between "Running the query…" and the moment DuckDB has the statement: an interrupt then hits
        // nothing and the statement runs to its end (aRunCanBeCancelled hung so under load). So the interrupt is repeated
        // until the run is over.
        let over = Flag()
        return await withTaskCancellationHandler {
            // Read-only, by DuckDB: what the model wrote cannot change anything, whatever it says.
            let outcome = await session.run(sql, options: .readOnly, onProgress: onProgress)
            over.set()
            return outcome
        } onCancel: {
            Task.detached {
                for _ in 0..<200 where !over.isSet {
                    session.interrupt()
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
    }

    /// Step 1: every table, view and added file with its columns, types, comments and a few
    /// values of each column (read through the preview's gate, three rows a table), cut to
    /// `maxCharacters`: tables that do not fit are named without their columns.
    /// The columns of the data files a question names, for the "Files" block: `DESCRIBE` of each (DuckDB reads
    /// the beginning of a file for it, nothing more), as "name TYPE, ...". Without them the model writes its
    /// first statement with column names it made up (`system`, `vendor`, `patient_id`), in two questions of
    /// three about a file (evaluation), and spends a third of its steps on the repair. At most
    /// four paths and sixty columns a file; of a folder, the first file of each kind; "" when there is nothing to add.
    /// Before the columns of a folder's files: that they are separate tables, when their columns differ (`AskTables`).
    public func columnFacts(for paths: [String]) async -> String {
        guard let session else { return "" }
        var lines: [String] = []
        var small = policy
        small.timeBudget = min(policy.timeBudget, factSeconds)
        /// One file's columns, and what is written in a local notation in it. `source` is what is read for the same columns
        /// (the file, or the pattern of the files like it); `others` says which those are.
        /// (It gives the names of all the file's columns back; `nil` when they were not read, or not all of them.)
        @discardableResult func look(at path: String, source: String, others: String = "") async -> [String]? {
            let kind = AskFileFacts.kind(ofName: (path as NSString).lastPathComponent).kind
            guard kind == .csv || kind == .parquet || kind == .json, AskFileFacts.isRegularFile(path) else { return nil }
            let one = AskSubject(path: path).source
            guard case .result(let handle) = await session.preview("DESCRIBE FROM \(one)", policy: small) else { return nil }
            defer { handle.dispose() }
            guard let page = try? await handle.page(offset: 0, count: 60), page.rowCount > 0 else { return nil }
            let names = handle.rowCount > page.rowCount ? nil : (0..<page.rowCount).map { page.text(row: $0, column: 0) ?? "" }
            if let names { noteColumns(names, of: path) }
            let columns = (0..<page.rowCount).map { "\(AskSQL.identifier(page.text(row: $0, column: 0) ?? "")) \(page.text(row: $0, column: 1) ?? "")" }
            lines.append("Columns of \(shownCell(path))\(others) (use these names exactly): " + columns.joined(separator: ", ")
                         + (handle.rowCount > page.rowCount ? ", and \(handle.rowCount - page.rowCount) more" : ""))
            // Numbers and dates in a local notation come as text: the first rows' texts, for the hint with the reader's options that read them.
            var texts: [String: [String]] = [:]
            if kind == .csv, case .result(let rows) = await session.preview("FROM \(one) LIMIT 20", policy: small) {
                defer { rows.dispose() }
                if let sample = try? await rows.page(offset: 0, count: 20) {
                    for (index, column) in rows.columns.enumerated() where column.shortTypeName.uppercased().hasPrefix("VARCHAR") {
                        texts[column.name] = (0..<sample.rowCount).compactMap { sample.text(row: $0, column: index) }
                    }
                }
            }
            // What the file is like beyond its columns (rows repeated, a totals row, numbers kept as text, times as numbers, a column a month),
            // from its first 100,000 rows. What that look says about a column's notation, the hint from twenty rows does not say otherwise.
            let described = (0..<page.rowCount).map { AskQuirks.Column(name: page.text(row: $0, column: 0) ?? "", type: page.text(row: $0, column: 1) ?? "") }
            let quirks = await quirkLines(of: one, source: source, columns: described, isCSV: kind == .csv, decimalCommas: Set(AskTools.decimalCommaColumns(texts)))
            if let hint = AskTools.localNotationHint(texts, source: source, except: quirks.owned) { lines.append(AskFileFacts.fromHome(hint, home: homeDirectory)) }
            for line in quirks.lines { lines.append(AskFileFacts.fromHome(line, home: homeDirectory)) }
            return names
        }
        for path in paths.prefix(4) {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { continue }
            guard directory.boolValue else {
                await look(at: path, source: AskSubject(path: path).source)
                continue
            }
            // A folder: every kind of data file in it (a series of files by its first one), at most eight kinds. Without
            // them a question about a folder of several tables was answered from one file (build 17: "what's in ~/lego ?"),
            // and the amounts of a folder of invoices stayed text (evaluation: the hint came only for a named file).
            let before = lines.count
            var tables: [AskTables.File] = []
            for group in AskFileFacts.facts(of: path, home: homeDirectory).dataGroups.prefix(8) {
                let star = group.pattern.replacingOccurrences(of: "#", with: "*")
                let pattern = AskSQL.literal(path + "/" + star)
                let names = await look(at: path + "/" + group.first, source: group.count == 1 ? AskSQL.literal(path + "/" + group.first) : pattern,
                                       others: group.count == 1 ? "" : " (the first of \(group.count) files \(star); all of them: FROM \(AskFileFacts.fromHome(pattern, home: homeDirectory)))")
                if let names { tables.append(AskTables.File(name: group.count == 1 ? group.first : star, columns: names)) }
            }
            // Files of one format whose columns differ are tables of their own: said before their columns, so that no pattern is read over them (AskTables.swift).
            lines.insert(contentsOf: AskTables.lines(for: tables), at: before)
        }
        return lines.joined(separator: "\n")
    }

    private static func all(_ values: [String], _ pattern: String) -> Bool {
        let filled = values.filter { !$0.isEmpty }
        return filled.count >= 3 && filled.allSatisfy { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    /// The columns whose sampled values are all numbers with a decimal comma, by name.
    static func decimalCommaColumns(_ texts: [String: [String]]) -> [String] {
        texts.filter { all($0.value, "^-?\\d{1,3}(\\.\\d{3})*,\\d+$|^-?\\d+,\\d+$") }.keys.sorted()
    }

    /// Text columns whose values are numbers with a decimal comma ("116.560,95", "12,5") or dates as dd.mm.yyyy: the line
    /// that says so and gives the options of read_csv that read them as numbers and dates (evaluation: the amounts
    /// of 24 invoice files were never parsed). `nil` when no column looks so in every sampled value.
    /// - Parameter except: columns whose notation the look at the file's first 100,000 rows has said (`AskQuirks.owned`).
    static func localNotationHint(_ texts: [String: [String]], source: String, except: Set<String> = []) -> String? {
        let numbers = decimalCommaColumns(texts).filter { !except.contains($0) }
        let dates = texts.filter { !except.contains($0.key) && all($0.value, "^\\d{1,2}\\.\\d{1,2}\\.\\d{4}$") }.keys.sorted()
        guard !numbers.isEmpty || !dates.isEmpty else { return nil }
        var options: [String] = []
        if !numbers.isEmpty { options += ["decimal_separator = ','"]; if texts.contains(where: { numbers.contains($0.key) && $0.value.contains { $0.contains(".") } }) { options.append("thousands = '.'") } }
        if !dates.isEmpty { options.append("dateformat = '%d.%m.%Y'") }
        var what: [String] = []
        if !numbers.isEmpty { what.append("\(numbers.map(AskSQL.identifier).joined(separator: ", ")) \(numbers.count == 1 ? "holds" : "hold") numbers written with a decimal comma (\(texts[numbers[0]]?.first ?? ""))") }
        if !dates.isEmpty { what.append("\(dates.map(AskSQL.identifier).joined(separator: ", ")) \(dates.count == 1 ? "holds" : "hold") dates as day.month.year") }
        let inner = source.hasPrefix("'") ? source : "'" + source + "'"
        return "As read plainly they are text: " + what.joined(separator: "; ") + ". To get numbers and dates, read with: read_csv(\(inner), " + options.joined(separator: ", ") + ") (the same options for a pattern of such files)."
    }

    /// One line before the tables: all of them by size. The digest lists tables in the catalog's order
    /// (by name), and a 9B model takes the first one whose columns fit: questions about trips were answered
    /// from a table of 300 candidates that stood before `trips` with its 4.8 million rows (evaluation
    /// and 1). `nil` for fewer than two tables with a known size.
    static func tableOverview(_ sizes: [(name: String, rows: Int)]) -> String? {
        guard sizes.count >= 2 else { return nil }
        let sorted = sizes.sorted { $0.rows != $1.rows ? $0.rows > $1.rows : $0.name < $1.name }
        let shown = sorted.prefix(30).map { "\($0.name) (\(Words.compact($0.rows)) rows)" }.joined(separator: ", ")
        return "Tables by size: " + shown + (sorted.count > 30 ? ", and \(sorted.count - 30) smaller ones" : "")
            + ". Use the table the question is about (its name says so); a much smaller table with similar columns is usually a selection from it, not the data."
    }

    /// A table as the model is told of it: its name, its kind and size, and its first sixty columns with the values seen in them.
    ///
    /// `most`: the characters it may take. A table that is longer (nested types of hundreds of fields, comments of
    /// pages: one such table was longer than the model's context) is told with its types and comments cut, and
    /// where that is not enough with the columns that fit and the count of the others. A table that fits is told
    /// whole, as it always was.
    static func tableLines(_ name: String, _ table: CatalogTable, values: [String: String], most: Int = .max) -> String {
        func cut(_ text: String, _ length: Int) -> String { text.count > length ? String(text.prefix(length)) + "…" : text }
        func told(short: Bool) -> [String] {
            let comment = table.comment.map { short ? cut($0, 120) : $0 }
            var lines = ["\(name) (\(table.kind.rawValue)" + (table.estimatedRowCount.map { ", about \(Words.compact($0)) rows" } ?? "") + ")" + (comment.map { " -- \($0)" } ?? "")]
            for column in table.columns.prefix(60) {
                let type = short ? cut(column.typeName, 60) : column.typeName
                let comment = column.comment.map { short ? cut($0, 60) : $0 }
                lines.append("  \(column.name) \(type)" + (comment.map { " -- \($0)" } ?? "") + (values[column.name].map { "  e.g. \($0)" } ?? ""))
            }
            return lines
        }
        let whole = told(short: false).joined(separator: "\n")
        guard whole.count > most else { return whole }
        let lines = told(short: true)
        var kept = [cut(lines[0], max(most, 200))]
        var used = kept[0].count
        for line in lines.dropFirst() {
            guard used + line.count + 1 <= most else { break }
            kept.append(line)
            used += line.count + 1
        }
        // (Counted of all its columns, not of the sixty: the statement shows all of them.)
        let left = table.columns.count - (kept.count - 1)
        if kept.count < lines.count { kept.append("  and \(Words.count(left)) more columns (see them with DESCRIBE \(name))") }
        return kept.joined(separator: "\n")
    }

    /// The tables that are not told with their columns. Their names, all of them where they fit `share` characters
    /// (that text is as it always was). Where they do not (a database of thousands of tables: the names alone were
    /// longer than the model's context, and every question ended as too long), the names that fit, how many more
    /// there are, and how one of those is found: there is no tool that searches the tables, the catalog is asked with a
    /// statement. A table among them that the question names is told with its columns, so that naming it is enough.
    static func moreTables(_ rest: [(name: String, table: CatalogTable)], share: Int, question: String) -> [String] {
        let start = "More tables (ask about them by name): "
        let all = rest.map(\.name).joined(separator: ", ")
        guard all.count > share else { return [start + all] }
        var shown: [String] = []
        var used = 0
        for (name, _) in rest {
            guard used + name.count + 2 <= share else { break }
            shown.append(name)
            used += name.count + 2
        }
        let more = "and \(Words.count(rest.count - shown.count)) more tables (find one, with its columns, by a word of its name: SELECT table_name, column_name, data_type FROM duckdb_columns() WHERE table_name ILIKE '%word%')"
        var parts = [start + (shown + [more]).joined(separator: ", ")]
        let low = question.lowercased()
        func isPlain(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }
        let words = Set(low.split { !isPlain($0) }.map(String.init))
        guard !words.isEmpty else { return parts }
        var named: [String] = []
        var length = 0
        for (name, table) in rest {
            let bare = table.name.lowercased()
            guard words.contains(bare) || (!bare.allSatisfy(isPlain) && bare.count > 2 && low.contains(bare)) else { continue }
            let text = tableLines(name, table, values: [:], most: max(share / 4, 2_000))
            // (A question that names many tables, or one of very long columns, does not bring the length back.)
            guard named.count < 8, length + text.count <= share / 4 || named.isEmpty else { break }
            named.append(text)
            length += text.count
        }
        if !named.isEmpty { parts.append("Named in the question:\n" + named.joined(separator: "\n\n")) }
        return parts
    }

    public func schemaDigest(maxCharacters: Int = 12_000, sampledTables: Int = 16, question: String = "") async -> String {
        let all = (try? await instanceCatalog()) ?? .empty
        var parts: [String] = []
        var rest: [(name: String, table: CatalogTable)] = []
        var used = 0, sampled = 0
        var sizes: [(name: String, rows: Int)] = []
        func samples(_ source: String, _ columns: [String]) async -> [String: String] {
            guard sampled < sampledTables, let session else { return [:] }
            sampled += 1
            var small = policy
            small.rowLimit = 3
            small.timeBudget = min(policy.timeBudget, sampleSeconds)
            guard case .result(let handle) = await session.preview("FROM \(source) LIMIT 3", policy: small) else { return [:] }
            defer { handle.dispose() }
            guard let page = try? await handle.page(offset: 0, count: 3) else { return [:] }
            var out: [String: String] = [:]
            for (index, column) in handle.columns.enumerated() {
                var seen: [String] = []
                for row in 0..<page.rowCount {
                    guard let text = page.text(row: row, column: index) else { continue }
                    let short = text.count > 24 ? String(text.prefix(24)) + "…" : text
                    if !seen.contains(short) { seen.append(short) }
                }
                if !seen.isEmpty { out[column.name] = seen.joined(separator: ", ") }
            }
            _ = columns
            return out
        }
        for database in all.databases {
            for schema in database.schemas {
                for table in schema.tables {
                    let name = qualifiedName(database, schema, table)
                    if let rows = table.estimatedRowCount { sizes.append((name, Int(rows))) }
                    guard used < maxCharacters else { rest.append((name, table)); continue }
                    let values = await samples(name, table.columns.map(\.name))
                    // (One table does not take more than what is left, or a quarter where less than that is left: a
                    // database that fits is told as it always was, one table of very long types is cut.)
                    let text = Self.tableLines(name, table, values: values, most: max(maxCharacters - used, maxCharacters / 4, 2_000))
                    used += text.count
                    parts.append(text)
                }
            }
        }
        // (A file that is there as a view stands among the tables above.)
        let views = AskFileViews.names(in: all)
        for subject in fileSubjects where !AskFileViews.covers(subject.path, views: views) {
            var lines = ["\(subject.isFolder ? "folder" : "file") \(subject.name): query it with FROM \(subject.source)"]
            if let session, case .result(let handle) = await session.preview("DESCRIBE FROM \(subject.source)", policy: policy) {
                if let page = try? await handle.page(offset: 0, count: 60) {
                    for row in 0..<page.rowCount { lines.append("  \(page.text(row: row, column: 0) ?? "") \(page.text(row: row, column: 1) ?? "")") }
                }
                handle.dispose()
            }
            parts.append(lines.joined(separator: "\n"))
        }
        if !rest.isEmpty { parts += Self.moreTables(rest, share: maxCharacters / 2, question: question) }
        if parts.isEmpty { return "There are no tables and no files to query." }
        if let overview = AskTools.tableOverview(sizes) { parts.insert(overview, at: 0) }
        return parts.joined(separator: "\n\n")
    }
}

public enum AskPipeline {
    /// Whether a question is (also) about how something works, so that the documentation is
    /// looked up for it: it asks how, what or why, or names a format, a function or the syntax.
    public static func wantsDocumentation(_ question: String) -> Bool {
        let lower = question.lowercased()
        let starts = ["how do", "how can", "how to", "what is a", "what is the difference", "what are", "why does", "can duckdb", "does duckdb", "explain"]
        let names = ["csv", "parquet", "json", "excel", "xlsx", "iceberg", "delta", "ducklake", "syntax", "function", "extension", "duckdb"]
        return starts.contains { lower.hasPrefix($0) } || names.contains { lower.contains($0) }
    }

    /// "Tried 2 times: Referenced column "amount" not found, fixed".
    public static func attemptsSummary(_ steps: [AskStep], fixed: Bool) -> String {
        let drafts = steps.filter { $0.kind == .query }
        guard drafts.count > 1, let first = drafts.first(where: \.isError)?.outcome else { return "" }
        var line = first.split(separator: "\n").first.map(String.init) ?? first
        for prefix in ["Binder Error: ", "Catalog Error: ", "Parser Error: "] where line.hasPrefix(prefix) { line = String(line.dropFirst(prefix.count)) }
        if line.count > 90 { line = String(line.prefix(90)) + "…" }
        if line.hasSuffix("!") || line.hasSuffix(".") { line.removeLast() }
        return "Tried \(drafts.count) times: \(line), \(fixed ? "fixed" : "not fixed")"
    }
}
