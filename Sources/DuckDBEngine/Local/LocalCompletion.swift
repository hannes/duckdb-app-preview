// Suggestions: DuckDB's own (sql_auto_complete), ordered and filled in with what the statement
// and the catalog say.
//
// DuckDB's function knows the grammar (what kind of word can stand here) and every name in the
// catalog, but not which tables the statement is about: after "c." it offers the columns of
// every table. So, on top of it:
//   - behind "alias." or "table.": the columns of that table only; behind "schema.": its tables;
//   - elsewhere: the columns of the tables in the statement's FROM first, then DuckDB's list;
//   - every suggestion with a line of detail (a column's type and table, a function's
//     signature) and, where DuckDB has one, a description.
import Foundation

final class LocalCompletion: Completion, @unchecked Sendable {
    /// Not kept alive by its suggestions: asked after the instance is gone, there are none.
    private weak var instance: LocalInstance?
    private let lock = NSLock()
    /// name (lower case) -> signature, description, kind. Read once: functions do not change
    /// often, and an extension that brings new ones is rare enough to wait for the next window.
    private var functions: [String: (signature: String, description: String?, isTable: Bool)]?

    init(instance: LocalInstance) { self.instance = instance }

    private struct Scope {
        /// alias or table name (lower case) -> the table
        var tables: [(alias: String, table: CatalogTable, schema: String)] = []
        var cteNames: [String] = []
    }

    private func functionDocumentation(_ instance: LocalInstance) async -> [String: (signature: String, description: String?, isTable: Bool)] {
        if let cached = lock.withLock({ functions }) { return cached }
        let sql = "SELECT function_name, function_type, array_to_string(parameters, ', '), coalesce(return_type, ''), description, count(*) OVER (PARTITION BY function_name)::VARCHAR "
            + "FROM duckdb_functions() QUALIFY row_number() OVER (PARTITION BY function_name ORDER BY description IS NULL, len(parameters)) = 1"
        var map: [String: (signature: String, description: String?, isTable: Bool)] = [:]
        if let rows = try? await instance.meta.perform({ try $0.execute(sql) }) {
            for row in 0..<rows.rowCount {
                guard let name = rows.cell(row, 0) else { continue }
                let isTable = rows.cell(row, 1) == "table"
                var signature = "\(name)(\(rows.cell(row, 2) ?? ""))"
                if let returns = rows.cell(row, 3), !returns.isEmpty { signature += " → \(returns)" } else if isTable { signature += " → TABLE" }
                if let overloads = rows.cell(row, 5).flatMap({ Int($0) }), overloads > 1 { signature += "  (+\(overloads - 1) more)" }
                map[name.lowercased()] = (signature, rows.cell(row, 4).flatMap { $0.isEmpty ? nil : $0 }, isTable)
            }
        }
        lock.withLock { functions = map }
        return map
    }

    private static func unquote(_ name: String) -> String {
        name.hasPrefix("\"") ? name.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).replacingOccurrences(of: "\"\"", with: "\"") : name
    }
    /// A name as it has to be written: quoted unless it is a plain lower-case word.
    private static func identifier(_ name: String) -> String {
        name.range(of: "^[a-z_][a-z0-9_]*$", options: .regularExpression) != nil ? name : sqlIdentifier(name)
    }

    /// The tables the statement reads, with their aliases: after FROM, JOIN and the commas of a FROM list.
    private func scope(of statement: String, catalog: CatalogSnapshot, _ instance: LocalInstance) -> Scope {
        let text = statement as NSString
        let tokens = instance.syntax.tokens(in: statement).filter { $0.kind != .comment }
        let words = tokens.map { text.substring(with: NSRange($0.range)) }
        var scope = Scope()
        scope.cteNames = instance.syntax.previewTargets(in: statement).compactMap { if case .cte(let name) = $0.kind { return LocalCompletion.unquote(name) } else { return nil } }
        var index = 0
        while index < tokens.count {
            let upper = words[index].uppercased()
            guard upper == "FROM" || upper == "JOIN" || (words[index] == "," && index > 0) else { index += 1; continue }
            var cursor = index + 1
            // name(.name)*
            var parts: [String] = []
            while cursor < tokens.count, tokens[cursor].kind == .identifier || (tokens[cursor].kind == .keyword && parts.isEmpty == false) {
                parts.append(LocalCompletion.unquote(words[cursor]))
                if cursor + 1 < tokens.count, words[cursor + 1] == "." { cursor += 2 } else { cursor += 1; break }
            }
            guard !parts.isEmpty else { index += 1; continue }
            if cursor < tokens.count, words[cursor] == "(" { index = cursor; continue }        // a table function
            var alias = parts.last!
            if cursor < tokens.count, words[cursor].uppercased() == "AS" { cursor += 1 }
            if cursor < tokens.count, tokens[cursor].kind == .identifier { alias = LocalCompletion.unquote(words[cursor]); cursor += 1 }
            if let (table, schema, _) = LocalCompletion.find(parts, in: catalog) { scope.tables.append((alias.lowercased(), table, schema)) }
            index = cursor
        }
        return scope
    }

    /// [table], [schema, table] or [database, schema, table] in the catalog; the main database and schema first.
    /// With the database's name when it is not the window's own (`nil` for that one).
    private static func find(_ parts: [String], in catalog: CatalogSnapshot) -> (CatalogTable, String, String?)? {
        let name = parts.last!.lowercased()
        let schemaName = parts.count >= 2 ? parts[parts.count - 2].lowercased() : nil
        let databaseName = parts.count >= 3 ? parts[parts.count - 3].lowercased() : nil
        for database in catalog.databases where databaseName == nil || database.name.lowercased() == databaseName {
            let schemas = database.schemas.sorted { ($0.name == "main" ? 0 : 1) < ($1.name == "main" ? 0 : 1) }
            for schema in schemas where schemaName == nil || schema.name.lowercased() == schemaName {
                if let table = schema.tables.first(where: { $0.name.lowercased() == name }) { return (table, schema.name, database.isMain ? nil : database.name) }
            }
        }
        // Two names can be a database and a table of its main schema: files.penguins.
        if parts.count == 2, let database = catalog.databases.first(where: { $0.name.lowercased() == schemaName }),
           let table = database.schemas.first(where: { $0.name == "main" })?.tables.first(where: { $0.name.lowercased() == name }) {
            return (table, "main", database.isMain ? nil : database.name)
        }
        return nil
    }

    func suggestions(for text: String, cursor: Int, limit: Int) async -> [Suggestion] {
        guard let instance, !instance.isClosed, limit > 0 else { return [] }
        let whole = text as NSString
        let end = max(0, min(cursor, whole.length))
        // The word being typed, and what stands before a dot in front of it.
        var start = end
        func isWord(_ unit: unichar) -> Bool {
            guard let scalar = UnicodeScalar(unit) else { return true }            // half of a surrogate pair: part of a word
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        }
        while start > 0, isWord(whole.character(at: start - 1)) { start -= 1 }
        let prefix = whole.substring(with: NSRange(location: start, length: end - start))
        let lowerPrefix = prefix.lowercased()
        var qualifier: String?
        if start > 0, whole.character(at: start - 1) == 46 /* . */ {
            var from = start - 1
            if from > 0, whole.character(at: from - 1) == 34 /* " */ {
                from -= 1
                // Back to the quote that opens the name: a quote written twice on the way is a quote of the name.
                while true {
                    while from > 0, whole.character(at: from - 1) != 34 { from -= 1 }
                    guard from > 1, whole.character(at: from - 2) == 34 else { break }
                    from -= 2
                }
                if from > 0 { qualifier = whole.substring(with: NSRange(location: from, length: start - 2 - from)).replacingOccurrences(of: "\"\"", with: "\"", options: .literal) }
            } else {
                while from > 0, isWord(whole.character(at: from - 1)) { from -= 1 }
                if from < start - 1 { qualifier = whole.substring(with: NSRange(location: from, length: start - 1 - from)) }
            }
        }
        let replace = start..<end
        let catalog = await instance.catalogForSuggestions()
        let statement = instance.syntax.statement(at: end, in: text)
        let scope = statement.map { self.scope(of: $0.text, catalog: catalog, instance) } ?? Scope()
        func matches(_ name: String) -> Bool { lowerPrefix.isEmpty || name.lowercased().hasPrefix(lowerPrefix) }
        func column(_ column: CatalogColumn, of table: CatalogTable, qualifiedBy alias: String? = nil) -> Suggestion {
            let written = LocalCompletion.identifier(column.name)
            return Suggestion(kind: .column, label: column.name, insertText: alias.map { "\(LocalCompletion.identifier($0)).\(written)" } ?? written, replace: replace,
                              detail: "\(column.typeName) · \(table.name)")
        }
        /// `database`: the table is in another database than the window's own (a view of a dropped file, in `files`;
        /// a table of an attached file). Where a table is named by itself it is written with what it takes to run:
        /// `files.penguins`, `sales.orders`, `side.sales.orders`. (The bare name was put in, and the statement failed.)
        func table(_ table: CatalogTable, schema: String, database: String? = nil, bare: Bool = false) -> Suggestion {
            var written = LocalCompletion.identifier(table.name)
            if !bare {
                if schema != "main" { written = LocalCompletion.identifier(schema) + "." + written }
                if let database { written = LocalCompletion.identifier(database) + "." + written }
            }
            return Suggestion(kind: table.kind == .view ? .view : .table, label: table.name, insertText: written, replace: replace,
                              detail: (database.map { $0 + " · " } ?? "") + (schema == "main" ? "" : schema + " · ") + (table.kind == .view ? "view" : "table")
                                  + (table.estimatedRowCount.map { ", about \($0) rows" } ?? ""))
        }

        // Behind a dot: what belongs to the name before it.
        if let qualifier {
            let name = qualifier.lowercased()
            var out: [Suggestion] = []
            for entry in scope.tables where entry.alias == name || entry.table.name.lowercased() == name {
                out += entry.table.columns.filter { matches($0.name) }.map { column($0, of: entry.table) }
                break
            }
            if out.isEmpty {
                for database in catalog.databases {
                    for schema in database.schemas where schema.name.lowercased() == name { out += schema.tables.filter { matches($0.name) }.map { table($0, schema: schema.name, bare: true) } }
                    if database.name.lowercased() == name {
                        // (A table of its main schema is named behind the database: files.penguins.)
                        for schema in database.schemas where schema.name == "main" { out += schema.tables.filter { matches($0.name) }.map { table($0, schema: schema.name, bare: true) } }
                        out += database.schemas.filter { matches($0.name) }.map { Suggestion(kind: .schema, label: $0.name, insertText: LocalCompletion.identifier($0.name), replace: replace, detail: "schema") }
                    }
                }
            }
            if out.isEmpty, let (found, _, _) = LocalCompletion.find([qualifier], in: catalog) {
                out += found.columns.filter { matches($0.name) }.map { column($0, of: found) }
            }
            if !out.isEmpty { return Array(out.prefix(limit)) }
        }

        // DuckDB's own list for the text before the cursor.
        let before = whole.substring(to: end)
        let sql = "SELECT suggestion, suggestion_type, extra_char FROM sql_auto_complete(\(sqlLiteral(before)), max_suggestion_count := \(min(200, max(limit * 3, 30))))"
        let rows = try? await instance.meta.perform { try $0.execute(sql) }
        let documentation = await functionDocumentation(instance)
        var out: [Suggestion] = []
        var seen: Set<String> = []
        func add(_ suggestion: Suggestion) {
            if seen.insert("\(suggestion.kind.rawValue)\u{0}\(suggestion.label.lowercased())\u{0}\(suggestion.detail ?? "")").inserted { out.append(suggestion) }
        }
        let kinds = (0..<(rows?.rowCount ?? 0)).map { LocalCompletion.kind(rows?.cell($0, 1) ?? "") }
        // The columns of the statement's own tables first, where DuckDB expects a column at all
        // (or a word has been begun). A name that two of them have is written with its table.
        if kinds.contains(.column) || (!lowerPrefix.isEmpty && rows != nil) {
            var counts: [String: Int] = [:]
            for entry in scope.tables { for item in entry.table.columns { counts[item.name.lowercased(), default: 0] += 1 } }
            for entry in scope.tables {
                for item in entry.table.columns where matches(item.name) {
                    add(column(item, of: entry.table, qualifiedBy: (counts[item.name.lowercased()] ?? 0) > 1 ? entry.alias : nil))
                }
            }
        }
        // The CTEs of the statement, where a table can stand or a word has been begun (DuckDB
        // sees only the text before the cursor, and not always them).
        for name in scope.cteNames where matches(name) && (kinds.contains(.table) || !lowerPrefix.isEmpty) {
            add(Suggestion(kind: .table, label: name, insertText: LocalCompletion.identifier(name), replace: replace, detail: "defined in this statement (WITH)"))
        }
        let inScope = Set(scope.tables.flatMap { $0.table.columns.map { $0.name.lowercased() } })
        var later: [Suggestion] = []
        for row in 0..<(rows?.rowCount ?? 0) {
            guard let raw = rows?.cell(row, 0) else { continue }
            let label = raw.trimmingCharacters(in: .whitespaces)
            let kind = kinds[row]
            let space = rows?.cell(row, 2) == " " ? " " : ""
            switch kind {
            case .column:
                if inScope.contains(LocalCompletion.unquote(label).lowercased()) { continue }          // listed above, with its table
                // A column of a table the statement does not read: after everything else.
                later.append(Suggestion(kind: .column, label: LocalCompletion.unquote(label), insertText: label, replace: replace, detail: scope.tables.isEmpty ? nil : "not in this statement's tables"))
            case .table:
                let name = LocalCompletion.unquote(label)
                if scope.cteNames.contains(where: { $0.lowercased() == name.lowercased() }) {
                    continue                                                                           // listed above
                } else if let (found, schema, database) = LocalCompletion.find([name], in: catalog) {
                    add(table(found, schema: schema, database: database))
                } else {
                    add(Suggestion(kind: .table, label: name, insertText: label, replace: replace))
                }
            case .function, .tableFunction:
                let known = documentation[label.lowercased()]
                add(Suggestion(kind: kind, label: label, insertText: label + "(", replace: replace, detail: known?.signature, documentation: known?.description))
            case .keyword:
                // In the case the word was begun in.
                let lower = !prefix.isEmpty && prefix == prefix.lowercased()
                let word = lower ? label.lowercased() : label.uppercased()
                add(Suggestion(kind: .keyword, label: word, insertText: word + space, replace: replace))
            default:
                add(Suggestion(kind: kind, label: label, insertText: label + space, replace: replace))
            }
        }
        for suggestion in later { add(suggestion) }
        return Array(out.prefix(limit))
    }

    private static func kind(_ name: String) -> SuggestionKind {
        switch name.replacingOccurrences(of: "SUGGEST_", with: "").replacingOccurrences(of: "_NAME", with: "").lowercased() {
        case "keyword": return .keyword
        case "table": return .table
        case "column": return .column
        case "scalar_function": return .function
        case "table_function": return .tableFunction
        case "type": return .type
        case "schema": return .schema
        case "catalog": return .database
        case "setting": return .setting
        case "pragma", "pragma_function": return .pragma
        case "file": return .file
        case "directory": return .directory
        case "variable": return .variable
        default: return .other
        }
    }
}
