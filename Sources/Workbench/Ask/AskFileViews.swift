// The files of a conversation as views, so that the SQL editor has them too: a schema of views on the
// files that are dropped, to be seen and queried in the query editor.
//
// What DuckDB 2.0.1 allows (tried through the engine, `Tests/DuckDBEngineTests/FileViewTests.swift`): the temporary
// catalog takes no schema of one's own (`CREATE SCHEMA temp.files`: "Cannot create non-temporary entry"), a temporary
// view belongs to the connection that made it (a query tab is another connection and does not see it), and the
// window's catalog leaves temporary objects out by its contract. So the views are plain views in a database in memory
// that the app attaches to the window's instance, `ATTACH ':memory:' AS files (READ_WRITE)`: every session of the
// window sees it, `FROM files.penguins` reads as a schema would, nothing is written into the person's database file
// (also when that one is open read-only), and it is gone with the instance. The sidebar lists it like any attached
// database.
//
// The app makes them, not the model: on a session of its own, apart from the conversation's (whose statements stay
// read-only). A view that cannot be made (a file DuckDB does not read, one that takes longer than `seconds` to look
// into) is left out and nothing is said.
//
// The model is told the views' names and writes them itself; no statement is rewritten for showing. A file that has
// its view is a table to it. The views are in its list of tables like
// any other, by the name a person types (`files.penguins`), with the path as the comment; the Files block gives the
// statements that read the file with the view's name where it gave them with the path, and says once which view the
// file is (`AskFileFacts.lines(views:)`). A file without a view is said by its path, as it always was. A file or folder
// that a question names (`AskFileFacts.paths`) gets its views as a dropped one does. A conversation is told the views
// of its own files only (`only(_:in:)`); the others stay in the database for the editor. So that the
// model is never told of a view that is not there, a turn waits for the views that are being made before it reads
// what there is (`AskConversationModel.waitForFileViews`); `budget` bounds that wait.
//
// Names: the file's, as an identifier that needs no quotes (lower case, everything but letters and digits is "_", no
// digit first, no keyword), with _2, _3 when it is taken. A folder is grouped as the Files block groups it
// (`AskFileFacts.dataGroups`): a file alone is a view, a series of files (the names alike but for their digits) is one
// view over its pattern, named after the folder when the folder holds nothing else and after what the names share
// otherwise. A view's comment is what it reads: by it a file that is dropped again finds its view.
import DuckDBEngine
import Foundation

public enum AskFileViews {
    /// The database's name: "files", or "files_2" and so on while that name is taken by something of the person's.
    public static let baseName = "files"
    /// The most views one drop makes (a folder of hundreds of different files).
    static let mostViews = 40
    /// The most seconds the look into one file may take.
    public static let seconds: TimeInterval = 5
    /// The most seconds one drop's views may take together (a turn waits for them): what is not made by then is read by its path.
    public static let budget: TimeInterval = 20

    /// A view to make.
    public struct Plan: Equatable, Sendable {
        /// The name wished for (unique names are given when it is made).
        public var name: String
        /// What it reads, as a person writes it: a path, or a folder's pattern. The view's comment.
        public var source: String
        /// What stands after FROM.
        public var from: String
        /// What stands after FROM when DuckDB does not know the file by its name (no extension, one of another format's).
        public var byKind: String?
    }

    /// What became of a drop's views.
    public struct Outcome: Equatable, Sendable {
        /// The database they are in; `nil` when there was nothing to make or it could not be attached.
        public var database: String?
        /// The views that were made, and the ones that were there for the same files.
        public var made: [String] = []
        public var kept: [String] = []
        /// What no view could be made of, by its source.
        public var failed: [String] = []
    }

    // MARK: names

    /// A file's name without what says its format: "ais-2025-06-30.csv.zst" is "ais-2025-06-30".
    static func stem(_ fileName: String) -> String {
        let ending = AskTables.ending(of: fileName)
        guard !ending.isEmpty, fileName.count > ending.count + 1 else { return fileName }
        return String(fileName.dropLast(ending.count + 1))
    }

    /// A text as an identifier that needs no quotes; "" when nothing of it is a letter or a digit.
    static func identifier(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) { out.append(scalar) } else if out.last != "_" { out.append("_") }
        }
        var name = String(out).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        guard let first = name.first else { return "" }
        if first.isNumber { name = "file_" + name }
        if AskSQL.GridModelKeywords.contains(name) { name += "_file" }
        return name
    }

    /// The view's name for a file or a folder of that name.
    public static func name(for fileName: String) -> String {
        let name = identifier(stem(fileName))
        return name.isEmpty ? "file" : name
    }

    /// `name`, or the first of name_2, name_3, … that is not taken (names compare without their case).
    static func unique(_ name: String, taken: Set<String>) -> String {
        var candidate = name, number = 2
        while taken.contains(candidate.lowercased()) { candidate = "\(name)_\(number)"; number += 1 }
        return candidate
    }

    // MARK: what to read

    /// A path in which nothing is a pattern: DuckDB reads `[`, `*` and `?` in a path as one.
    static func literally(_ path: String) -> String {
        path.replacingOccurrences(of: "[", with: "[[]").replacingOccurrences(of: "*", with: "[*]").replacingOccurrences(of: "?", with: "[?]")
    }

    private static let readers: [AskFileFacts.Kind: String] = [.csv: "read_csv", .parquet: "read_parquet", .json: "read_json"]

    private static func file(_ path: String, kind: AskFileFacts.Kind) -> Plan {
        let literal = AskSQL.literal(literally(path))
        return Plan(name: name(for: (path as NSString).lastPathComponent), source: path, from: literal, byKind: readers[kind].map { "\($0)(\(literal))" })
    }

    /// The views of a folder's files, grouped as the Files block groups them. `name`: the folder's (an archive's).
    private static func folder(_ facts: AskFileFacts, name: String) -> [Plan] {
        let root = facts.path, groups = facts.dataGroups
        if groups.isEmpty, let below = facts.below, let reader = readers[AskFileFacts.kind(ofName: "x." + below.kind).kind] {
            // (Data in the folders below, year=2024/month=1/…: one table, the folders' names as columns.)
            let pattern = "/**/*." + below.kind, literal = AskSQL.literal(literally(root) + pattern)
            return [Plan(name: self.name(for: name), source: root + pattern, from: literal, byKind: "\(reader)(\(literal))")]
        }
        return groups.prefix(mostViews).map { group in
            let kind = AskFileFacts.kind(ofName: group.first).kind
            guard group.count > 1 else { return file(root + "/" + group.first, kind: kind) }
            let literal = AskSQL.literal(literally(root) + "/" + literally(group.pattern).replacingOccurrences(of: "#", with: "*"))
            let shared = identifier(stem(group.pattern).replacingOccurrences(of: "#", with: ""))
            return Plan(name: groups.count == 1 || shared.isEmpty ? self.name(for: name) : shared, source: root + "/" + group.pattern.replacingOccurrences(of: "#", with: "*"),
                        from: literal, byKind: readers[kind].map { "\($0)(\(literal))" })
        }
    }

    /// The views for what was dropped, in its order; nothing twice. Looks at the files' names and first bytes only.
    /// - Parameter excel: workbooks can be read (the extension is loaded: the app does not fetch it for a view).
    public static func plans(for paths: [String], home: String = NSHomeDirectory(), excel: Bool = false) -> [Plan] {
        var plans: [Plan] = []
        for path in paths {
            let facts = AskFileFacts.facts(of: path, home: home)
            guard facts.exists else { continue }
            var found: [Plan] = []
            switch facts.kind {
            case .csv, .parquet, .json: found = [file(facts.path, kind: facts.kind)]
            case .excel: if excel { found = [Plan(name: name(for: facts.name), source: facts.path, from: "read_xlsx(\(AskSQL.literal(facts.path)))")] }
            case .folder: found = folder(facts, name: facts.name)
            case .archive:
                // (Unpacked by the app: the folder it is in, under the archive's name.)
                guard let unpacked = facts.unpacked else { break }
                var inside = facts
                inside.path = unpacked
                found = folder(inside, name: stem(facts.name))
            case .database, .sql, .text, .unknown: break
            }
            for plan in found where !plans.contains(where: { $0.source == plan.source }) { plans.append(plan) }
        }
        return Array(plans.prefix(mostViews))
    }

    // MARK: the database

    /// Whether a database is the one the views are in: attached, in memory, and of the name. (A database in memory that
    /// the person attached under this very name counts as it.)
    public static func holdsViews(_ database: CatalogDatabase) -> Bool {
        guard !database.isMain, database.path == nil else { return false }
        let name = database.name.lowercased()
        return name == baseName || name.range(of: "^\(baseName)_[0-9]+$", options: .regularExpression) != nil
    }

    /// The database's name in this catalog, and whether it is there. A name that a database of the person's has, or a
    /// schema of theirs (`files.x` would be ambiguous), is passed over.
    static func database(in snapshot: CatalogSnapshot) -> (name: String, exists: Bool) {
        if let there = snapshot.databases.first(where: holdsViews) { return (there.name, true) }
        var taken = Set(snapshot.databases.map { $0.name.lowercased() })
        for database in snapshot.databases { for schema in database.schemas { taken.insert(schema.name.lowercased()) } }
        return (unique(baseName, taken: taken), false)
    }

    /// A view's name as a person types it in the SQL editor and as the model is told it: `files.penguins`.
    public static func qualified(_ view: String, in database: String) -> String { AskSQL.identifier(database) + "." + AskSQL.identifier(view) }

    /// The views there are, by what they read (a path, or a folder's pattern): their names as `qualified` gives them.
    public static func names(in snapshot: CatalogSnapshot) -> [String: String] {
        var names: [String: String] = [:]
        for database in snapshot.databases where holdsViews(database) {
            for table in database.schemas.flatMap(\.tables) { if let source = table.comment, table.kind == .view { names[source] = qualified(table.name, in: database.name) } }
        }
        return names
    }

    /// The catalog with only those views that read one of `files` (a file, or what is in a folder): the views of
    /// files that belong to one conversation. The views of the others stay in the database, for the SQL editor.
    public static func only(_ files: [String], in snapshot: CatalogSnapshot) -> CatalogSnapshot {
        var all = snapshot
        for index in all.databases.indices where holdsViews(all.databases[index]) {
            for schema in all.databases[index].schemas.indices {
                all.databases[index].schemas[schema].tables.removeAll { table in
                    guard table.kind == .view, let source = table.comment else { return false }
                    return !files.contains { source == $0 || source.hasPrefix($0 + "/") }
                }
            }
        }
        return all
    }

    /// Whether something that was dropped is there as views: the file's own, or those of a folder's files.
    public static func covers(_ path: String, views: [String: String]) -> Bool {
        views[path] != nil || views.keys.contains { $0.hasPrefix(path + "/") }
    }

    /// What the views a statement names read: for the words under an error that give the file's reader with options
    /// (`AskAdvice`), which needs the path.
    static func sources(namedIn sql: String, views: [String: String]) -> [String] {
        let low = sql.lowercased()
        return views.filter { low.contains($0.value.lowercased()) }.map(\.key).sorted()
    }

    // MARK: making them

    static func attach(_ database: String) -> String { "ATTACH ':memory:' AS \(AskSQL.identifier(database)) (READ_WRITE)" }
    static func create(_ name: String, in database: String, from: String) -> String {
        "CREATE VIEW \(target(name, in: database)) AS FROM \(from)"
    }
    static func comment(_ name: String, in database: String, source: String) -> String {
        "COMMENT ON VIEW \(target(name, in: database)) IS \(AskSQL.literal(source))"
    }
    private static func target(_ name: String, in database: String) -> String { [database, "main", name].map(AskSQL.identifier).joined(separator: ".") }

    /// One at a time in the process: two conversations that come back together would each attach the database and take the same names.
    private actor Line {
        private var last: Task<Void, Never>?
        func next<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
            let before = last
            let task = Task { () -> T in
                await before?.value
                return await work()
            }
            last = Task { _ = await task.value }
            return await task.value
        }
    }
    private static let line = Line()

    /// A statement of the app's own, to its end or to `seconds`; DuckDB's words when it failed.
    private static func run(_ sql: String, on session: Session, seconds: TimeInterval) async -> String? {
        let over = Flag()
        let watch = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
            while !over.isSet, !Task.isCancelled {
                session.interrupt()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let outcome = await session.run(sql, onProgress: nil)
        over.set()
        watch.cancel()
        switch outcome.status {
        case .result(let handle): handle.dispose(); return nil
        case .failed(let error): return error.message
        case .interrupted: return "interrupted"
        default: return nil
        }
    }

    /// Makes the views for what was dropped in the instance's database of views, attaching it first when it is not
    /// there. A file that has its view keeps it. Never throws and says nothing: what could not be made is in `failed`.
    @discardableResult
    public static func make(for paths: [String], in instance: Instance, home: String = NSHomeDirectory(), seconds: TimeInterval = AskFileViews.seconds,
                            budget: TimeInterval = AskFileViews.budget) async -> Outcome {
        await line.next { await makeNow(for: paths, in: instance, home: home, seconds: seconds, budget: budget) }
    }

    private static func makeNow(for paths: [String], in instance: Instance, home: String, seconds: TimeInterval, budget: TimeInterval) async -> Outcome {
        var outcome = Outcome()
        let started = Date()
        var excel = false
        if paths.contains(where: { AskFileFacts.kind(ofName: ($0 as NSString).lastPathComponent).kind == .excel }) {
            excel = ((try? await instance.extensions.list()) ?? []).contains { $0.name == "excel" && ($0.state == .loaded || $0.state == .builtIn) }
        }
        let wantsExcel = excel
        let plans = await Task.detached { Self.plans(for: paths, home: home, excel: wantsExcel) }.value
        guard !plans.isEmpty, let snapshot = try? await instance.catalog.snapshot(), let session = try? instance.newSession() else { return outcome }
        defer { session.close() }
        let database = database(in: snapshot)
        if !database.exists, await run(attach(database.name), on: session, seconds: seconds) != nil {
            outcome.failed = plans.map(\.source)
            return outcome
        }
        outcome.database = database.name
        let there = snapshot.databases.first { $0.name == database.name }?.schemas.flatMap(\.tables) ?? []
        var taken = Set(there.map { $0.name.lowercased() })
        var bySource: [String: String] = [:]
        for table in there { if let comment = table.comment { bySource[comment] = table.name } }
        for plan in plans {
            if let name = bySource[plan.source] { outcome.kept.append(name); continue }
            guard Date().timeIntervalSince(started) < budget else { outcome.failed.append(plan.source); continue }
            let name = unique(plan.name, taken: taken)
            var failure = await run(create(name, in: database.name, from: plan.from), on: session, seconds: seconds)
            if failure != nil, failure != "interrupted", let byKind = plan.byKind { failure = await run(create(name, in: database.name, from: byKind), on: session, seconds: seconds) }
            guard failure == nil else { outcome.failed.append(plan.source); continue }
            _ = await run(comment(name, in: database.name, source: plan.source), on: session, seconds: seconds)
            taken.insert(name.lowercased())
            bySource[plan.source] = name
            outcome.made.append(name)
        }
        return outcome
    }
}
