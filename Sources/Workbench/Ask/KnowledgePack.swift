// The documentation pack: one DuckDB database file, bundled with the app, searched through
// the engine on an instance of its own. So looking something up is local, uses no second
// search engine, and never touches the person's database.
//
// The file (format 1), written by scripts/build-knowledge-pack.sh:
//
//   pack_info(key VARCHAR, value VARCHAR)      format, duckdb_version, built_at, source, licence
//   passages(ord INTEGER, id VARCHAR, title VARCHAR, section VARCHAR, topic VARCHAR,
//            url VARCHAR, body VARCHAR)        one row per section of a page, in reading order
//   an index of DuckDB's full-text search over title, section and body
//   (PRAGMA create_fts_index('passages', 'id', 'title', 'section', 'body')), which is the
//   schema fts_main_passages inside the same file.
//
// Searching uses the index (BM25) when the fts extension can be loaded WITHOUT the network:
// the pack's instance never installs anything. Where it cannot, the passages are ranked by
// the words they share with the question, in plain SQL: worse, but never nothing.
import Assistant
import DuckDBEngine
import Foundation

public actor KnowledgePack: KnowledgeSource {
    public static let formatVersion = 1
    /// The tables of a pack. The build script has the same statements; a test holds the two together.
    public static let schema = [
        "CREATE TABLE pack_info (key VARCHAR, value VARCHAR)",
        "CREATE TABLE passages (ord INTEGER, id VARCHAR, title VARCHAR, section VARCHAR, topic VARCHAR, url VARCHAR, body VARCHAR)",
    ]
    public static let indexStatement = "PRAGMA create_fts_index('passages', 'id', 'title', 'section', 'body', stemmer = 'english', overwrite = 1)"

    private let engine: Engine
    private let file: URL
    private let options: InstanceOptions
    private var instance: Instance?
    private var session: Session?
    private var failed = false
    /// Whether the full-text index answers; `nil` until it was tried.
    public private(set) var usesFullTextIndex: Bool?

    /// - Parameter options: how the app opens databases (the extension directory); the pack
    ///   is opened read-only, never installs an extension and keeps no results.
    public init(engine: Engine, file: URL, options: InstanceOptions = InstanceOptions()) {
        self.engine = engine
        self.file = file
        var mine = options
        mine.readOnly = true
        mine.autoinstallExtensions = false
        mine.autoloadExtensions = true
        mine.resultStoreKey = nil
        self.options = mine
    }

    private func open() async -> Session? {
        if let session { return session }
        guard !failed, FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let instance = try await engine.open(.file(file), options: options)
            self.instance = instance
            session = try instance.newSession()
        } catch {
            failed = true
        }
        return session
    }

    public func close() async {
        session = nil
        await instance?.close()
        instance = nil
    }

    /// Runs a statement of the pack's own and gives its rows as text.
    private func rows(_ sql: String) async -> [[String?]]? {
        guard let session = await open() else { return nil }
        guard case .result(let handle) = await session.run(sql, onProgress: nil).status else { return nil }
        defer { handle.dispose() }
        guard let page = try? await handle.page(offset: 0, count: 200, structured: false, textLimit: nil) else { return nil }
        return (0..<page.rowCount).map { Array(page.row($0)) }
    }

    public func info() async -> KnowledgePackInfo? {
        guard let pairs = await rows("SELECT key, value FROM pack_info") else { return nil }
        let values = Dictionary(pairs.compactMap { row in row[0].map { ($0, row[1] ?? "") } }, uniquingKeysWith: { first, _ in first })
        let count = await rows("SELECT count(*) FROM passages")?.first?.first.flatMap { $0 }.flatMap(Int.init) ?? 0
        return KnowledgePackInfo(duckdbVersion: values["duckdb_version"] ?? "", builtAt: values["built_at"] ?? "", source: values["source"] ?? "",
                                 licence: values["licence"] ?? "", passageCount: count)
    }

    private static let columns = "id, title, section, topic, url, body"

    private static func passage(_ row: [String?]) -> DocPassage? {
        guard row.count >= 6, let id = row[0] else { return nil }
        return DocPassage(id: id, title: row[1] ?? "", section: row[2] ?? "", text: row[5] ?? "", url: row[4], topic: row[3] ?? "")
    }

    /// The ranking without the index: three points for a word in the title or section, one in the body.
    static func scoringSQL(words: [String], limit: Int) -> String {
        let terms = words.prefix(8).map { word -> String in
            let literal = AskSQL.literal(word)
            return "(CASE WHEN contains(lower(title || ' ' || section || ' ' || id), \(literal)) THEN 3 ELSE 0 END + CASE WHEN contains(lower(body), \(literal)) THEN 1 ELSE 0 END)"
        }
        return "SELECT \(columns) FROM (SELECT *, \(terms.joined(separator: " + ")) AS score FROM passages) WHERE score > 0 ORDER BY score DESC, ord LIMIT \(limit)"
    }

    static func indexSQL(query: String, limit: Int) -> String {
        "SELECT \(columns) FROM (SELECT *, fts_main_passages.match_bm25(id, \(AskSQL.literal(query))) AS score FROM passages) WHERE score IS NOT NULL ORDER BY score DESC, ord LIMIT \(limit)"
    }

    public func search(_ query: String, limit: Int, excerptCharacters: Int) async -> [DocPassage] {
        let words = InMemoryKnowledgeSource.words(query)
        guard !words.isEmpty else { return [] }
        var found: [[String?]]?
        if usesFullTextIndex != false {
            found = await rows(Self.indexSQL(query: words.joined(separator: " "), limit: limit))
            usesFullTextIndex = found != nil
        }
        if found == nil { found = await rows(Self.scoringSQL(words: words, limit: limit)) }
        return (found ?? []).compactMap(Self.passage).map { passage in
            var short = passage
            short.text = InMemoryKnowledgeSource.excerpt(of: passage.text, around: words, limit: excerptCharacters)
            return short
        }
    }

    public func read(_ id: String) async -> DocPassage? {
        await rows("SELECT \(Self.columns) FROM passages WHERE id = \(AskSQL.literal(id)) LIMIT 1")?.first.flatMap(Self.passage)
    }

    // MARK: building one

    /// The statements that fill a pack (after `schema`), for the app's own tests and for a
    /// pack made from passages in memory. The index is not among them: making it needs the
    /// fts extension, which the build script installs and the app never does.
    public static func fillStatements(passages: [DocPassage], info: KnowledgePackInfo) -> [String] {
        let facts = [("format", String(formatVersion)), ("duckdb_version", info.duckdbVersion), ("built_at", info.builtAt), ("source", info.source), ("licence", info.licence)]
        var statements = ["INSERT INTO pack_info VALUES " + facts.map { "(\(AskSQL.literal($0.0)), \(AskSQL.literal($0.1)))" }.joined(separator: ", ")]
        for (ord, passage) in passages.enumerated() {
            let values = [passage.id, passage.title, passage.section, passage.topic, passage.url ?? "", passage.text].map(AskSQL.literal).joined(separator: ", ")
            statements.append("INSERT INTO passages VALUES (\(ord), \(values))")
        }
        return statements
    }

    /// Writes a pack file from passages, through the engine. Without the full-text index
    /// unless `index` (which needs the fts extension to be installed where `options` says).
    public static func build(at file: URL, passages: [DocPassage], info: KnowledgePackInfo, engine: Engine, options: InstanceOptions = InstanceOptions(), index: Bool = false) async throws {
        var mine = options
        mine.resultStoreKey = nil
        let instance = try await engine.open(.file(file), options: mine)
        do {
            let session = try instance.newSession()
            for statement in schema + fillStatements(passages: passages, info: info) + (index ? [indexStatement] : []) {
                if case .failed(let error) = await session.run(statement, onProgress: nil).status { throw EngineError.sql(error) }
            }
        } catch {
            await instance.close()
            throw error
        }
        await instance.close()
    }
}
