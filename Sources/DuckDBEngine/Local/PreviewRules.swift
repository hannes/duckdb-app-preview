// What the database itself says about its functions, views and macros, for the rules of live
// querying: the text of a statement does not show what a view or a macro reaches, nor
// whether a function it calls changes something.
import Foundation

/// Read from a session's own connection (so that its temporary views and macros are in it)
/// whenever the catalog may have changed.
struct PreviewRules {
    /// Whether the database could be asked. It cannot while an interrupt is being taken (the question is a statement
    /// like any other) or once the connection is closed: such rules know no function at all, and are not kept.
    var isRead = true
    /// Functions that must not run by typing: table functions other than the ones known to
    /// only read, and scalar functions that DuckDB marks as having side effects, other than
    /// the ones known to be harmless.
    var deniedCalls: Set<String> = []
    /// Every table function and table macro there is: a call where a table stands that is
    /// none of these is of an extension that is not loaded yet, and is not previewed either.
    var tableFunctions: Set<String> = []
    /// Views and macros of the user's whose definition reaches something that is not
    /// previewed (directly, or through another view or macro), with what.
    var tainted: [String: PreviewRefusal] = [:]
    /// The text of every view and macro of the user's, by name: what a statement that names
    /// one reads is in there, not in the statement (LocalExploring.swift).
    var definitions: [String: String] = [:]

    /// Table functions that only read what is in the database or make rows up.
    static let readOnlyTableFunctions: Set<String> = [
        "range", "generate_series", "unnest", "repeat", "repeat_row", "test_all_types", "test_vector_types", "summary", "json_each", "json_tree",
        "icu_calendar_names", "pg_timezone_names", "sql_auto_complete", "sql_tokenize", "check_peg_parser", "which_secret", "seq_scan", "histogram",
        "histogram_values", "generate_subscripts",
    ]
    /// Scalar functions that DuckDB counts as having side effects because their value differs
    /// from call to call, and that change nothing.
    static let harmlessVolatile: Set<String> = [
        "random", "uuid", "gen_random_uuid", "uuidv4", "uuidv7", "current_connection_id", "current_query", "current_query_id", "current_transaction_id",
        "stats", "vector_type", "error", "currval", "sleep_ms",
    ]
    /// Words that stand after FROM before a parenthesis without being a function.
    static let notCalls: Set<String> = ["lateral", "values", "only", "pivot", "unpivot", "table", "select", "from", "with", "describe", "summarize", "show"]
    static func isReadOnlyTableFunction(_ name: String, policy: PreviewPolicy) -> Bool {
        name.hasPrefix("duckdb_") || name.hasPrefix("pragma_") || readOnlyTableFunctions.contains(name) || policy.fileFunctions.contains(name)
    }

    static func read(_ connection: NativeConnection, syntax: SQLSyntax) -> PreviewRules {
        var rules = PreviewRules()
        let policy = PreviewPolicy.standard
        var definitions: [(name: String, text: String)] = []
        guard let functions = try? connection.rows("SELECT lower(function_name), function_type, coalesce(has_side_effects, false)::VARCHAR, internal::VARCHAR, coalesce(macro_definition, '') FROM duckdb_functions()") else {
            rules.isRead = false
            return rules
        }
        for row in functions {
            guard let name = row[0], let type = row[1] else { continue }
            switch type {
            case "table":
                rules.tableFunctions.insert(name)
                if !isReadOnlyTableFunction(name, policy: policy) { rules.deniedCalls.insert(name) }
            case "scalar":
                if row[2] == "true", !harmlessVolatile.contains(name) { rules.deniedCalls.insert(name) }
            case "macro", "table_macro":
                if type == "table_macro" { rules.tableFunctions.insert(name) }
                if row[3] != "true", let text = row[4], !text.isEmpty { definitions.append((name, text)) }
            default: break
            }
        }
        guard let views = try? connection.rows("SELECT lower(view_name), sql FROM duckdb_views() WHERE NOT internal") else {
            rules.isRead = false
            return rules
        }
        for row in views {
            if let name = row[0], let text = row[1] { definitions.append((name, text)) }
        }
        // What each definition reaches by itself, then through the others, until nothing changes.
        var names: [String: Set<String>] = [:]
        for definition in definitions {
            rules.definitions[definition.name] = definition.text
            if let reason = rules.refusal(ofText: definition.text, policy: policy, syntax: syntax, remoteAsIs: true) { rules.tainted[definition.name] = reason }
            names[definition.name, default: []].formUnion(PreviewRules.names(in: definition.text, syntax: syntax))
        }
        var changed = true
        while changed {
            changed = false
            for (name, used) in names where rules.tainted[name] == nil {
                if let through = used.first(where: { $0 != name && rules.tainted[$0] != nil }) { rules.tainted[name] = rules.tainted[through]; changed = true }
            }
        }
        return rules
    }

    /// Every name in a text, lower case, without quotes.
    static func names(in sql: String, syntax: SQLSyntax) -> Set<String> {
        let text = sql as NSString
        var found: Set<String> = []
        for token in syntax.tokens(in: sql) where token.kind == .identifier || token.kind == .keyword {
            found.insert(text.substring(with: NSRange(token.range)).trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased())
        }
        return found
    }

    /// What in a text is not to run by typing, by the policy's own rules and by what the
    /// database says. `remoteAsIs`: a remote file is reported as `.remoteSource` whatever the
    /// policy's mode (for definitions; the mode is applied where the statement is judged).
    private func refusal(ofText sql: String, policy: PreviewPolicy, syntax: SQLSyntax, remoteAsIs: Bool) -> PreviewRefusal? {
        if let found = policy.remoteOrDenied(in: sql, syntax: syntax) { return found }
        let tokens = syntax.tokens(in: sql)
        for call in policy.calls(in: sql, tokens: tokens) {
            if deniedCalls.contains(call.name) { return .deniedFunction(call.name) }
            // Where a table stands: only what is known, and known to read.
            // (A known one that does not only read is in `deniedCalls`; a table macro of the user's is judged by its definition.)
            if call.afterFrom, !PreviewRules.notCalls.contains(call.name), !tableFunctions.contains(call.name) { return .deniedFunction(call.name) }
        }
        return nil
    }

    /// For a statement that passed `PreviewPolicy.refusal`: what the database knows against
    /// previewing it. A view or macro over a remote file follows the policy's mode like the file itself.
    func refusal(of sql: String, policy: PreviewPolicy, syntax: SQLSyntax) -> PreviewRefusal? {
        if let found = refusal(ofText: sql, policy: policy, syntax: syntax, remoteAsIs: false), !isRemote(found) { return found }
        for name in PreviewRules.names(in: sql, syntax: syntax) {
            guard let reason = tainted[name] else { continue }
            guard case .remoteSource(let scheme) = reason else { return reason }
            if policy.serverSchemes.contains(scheme) { return reason }
            switch policy.remotePreviews {
            case .off: return .remotePreviewsOff(scheme)
            case .ask: return .remoteNeedsConsent(scheme)
            case .on: continue
            }
        }
        return nil
    }
    private func isRemote(_ refusal: PreviewRefusal) -> Bool { if case .remoteSource = refusal { return true }; return false }

    /// For `check` and `explain`, which must not reach the network or change anything: true
    /// when binding the statement could.
    func mustNotBeBound(_ sql: String, policy: PreviewPolicy, syntax: SQLSyntax) -> Bool {
        if refusal(ofText: sql, policy: policy, syntax: syntax, remoteAsIs: true) != nil { return true }
        return PreviewRules.names(in: sql, syntax: syntax).contains { tainted[$0] != nil }
    }
}
