// The sidebar's tree: attached databases, their schemas, tables and views, and columns, built
// from a `CatalogSnapshot`. Children are made when a node is first opened, so a catalog with
// thousands of tables costs what is on screen; a filter keeps the tables and columns whose
// names contain the text, with the databases and schemas above them.
import DuckDBEngine
import Foundation

/// One row of the sidebar. A class, because the outline view keeps its items by identity;
/// `path` identifies the same entry in the next snapshot, so that what was open stays open.
public final class CatalogNode: Hashable {
    public enum Kind: Equatable, Sendable {
        case database(isMain: Bool, isReadOnly: Bool, path: String?)
        case schema
        case table, view
        case column(ColumnClass)
    }

    public let kind: Kind
    public let name: String
    /// Beside the name, in the secondary colour: a column's type, a table's row count.
    public let detail: String?
    /// The names from the database down to this node.
    public let path: [String]
    public private(set) weak var parent: CatalogNode?
    /// The database or schema that unqualified names resolve to in the query tab on screen.
    public let isCurrent: Bool
    private let makeChildren: (CatalogNode) -> [CatalogNode]
    private var made: [CatalogNode]?
    /// For tables and views: the snapshot's entry, for definitions and SELECT lists.
    public let table: CatalogTable?
    /// For a database with exactly one schema: that schema's name. The schema then has no row
    /// of its own: the database's row reads "database › schema" and its children are the
    /// schema's tables and views (whose `path` still names the schema: only the row is folded
    /// away, nothing of the model).
    public let foldedSchema: String?

    init(kind: Kind, name: String, detail: String?, path: [String], parent: CatalogNode?, table: CatalogTable? = nil, isCurrent: Bool = false,
         foldedSchema: String? = nil, children: @escaping (CatalogNode) -> [CatalogNode]) {
        self.foldedSchema = foldedSchema
        self.isCurrent = isCurrent
        self.kind = kind
        self.name = name
        self.detail = detail
        self.path = path
        self.parent = parent
        self.table = table
        makeChildren = children
    }

    public var children: [CatalogNode] {
        if let made { return made }
        let new = makeChildren(self)
        made = new
        return new
    }

    public var isExpandable: Bool {
        if case .column = kind { return false }
        return true
    }

    public var isTableOrView: Bool { kind == .table || kind == .view }

    /// The path of the schema this row stands for: a schema's own, and for a database that
    /// shows its only schema's tables that schema's. `nil` for everything else.
    public var schemaPath: [String]? {
        if kind == .schema { return path }
        return foldedSchema.map { path + [$0] }
    }

    /// The paths under which this row counts as open: its own, and for a folded database also
    /// its schema's, so that a second schema appearing finds the tables as open as they were.
    public var expansionPaths: [[String]] { [path] + (foldedSchema.map { [path + [$0]] } ?? []) }

    /// The SF Symbol of the row.
    public var symbolName: String {
        switch kind {
        case .database: return "cylinder.split.1x2"
        case .schema: return "square.stack.3d.up"
        case .table: return "tablecells"
        case .view: return "eye"
        case .column(let type):
            switch type {
            case .number: return "number"
            case .text: return "textformat"
            case .boolean: return "checkmark.square"
            case .temporal: return "calendar"
            case .nested: return "curlybraces"
            case .binary: return "square.grid.3x3.fill"
            case .other: return "tag"
            }
        }
    }

    public var database: CatalogNode? {
        var node: CatalogNode? = self
        while let current = node {
            if case .database = current.kind { return current }
            node = current.parent
        }
        return nil
    }

    public var isMainDatabase: Bool {
        if case .database(let isMain, _, _)? = database?.kind { return isMain }
        return false
    }

    /// The node's name as a statement of this instance writes it: `schema.table` for a table
    /// (see `SQLText.qualified`), the quoted name for everything else.
    public func sqlName(syntax: SQLSyntax?, current: CurrentNamespace? = nil) -> String {
        if isTableOrView, path.count == 3 {
            // Relative to what the tab's session resolves names against: a table of the current
            // schema bare, of another schema `schema.table`, of another database in full.
            if let current {
                var parts = [path[2]]
                if path[0] != current.database { parts = path } else if path[1] != current.schema { parts = [path[1], path[2]] }
                return parts.map { SQLText.quoted($0, syntax: syntax) }.joined(separator: ".")
            }
            return SQLText.qualified(database: path[0], isMainDatabase: isMainDatabase, schema: path[1], table: path[2], syntax: syntax)
        }
        return SQLText.quoted(name, syntax: syntax)
    }

    public static func == (a: CatalogNode, b: CatalogNode) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

public enum CatalogTree {
    /// The top level (one node per database) for a snapshot. `filter` is matched without
    /// regard to case against table, view and column names: a table that matches is shown with
    /// all its columns, a table of which only columns match with those columns.
    ///
    /// With `current`, the database the tab's session uses comes first (the others follow by
    /// name) and it and its current schema are marked.
    public static func roots(of snapshot: CatalogSnapshot, filter: String = "", current: CurrentNamespace? = nil) -> [CatalogNode] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        var databases = snapshot.databases
        if let current, let index = databases.firstIndex(where: { $0.name == current.database }) {
            let first = databases.remove(at: index)
            databases = [first] + databases.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }
        return databases.compactMap { database -> CatalogNode? in
            let schemas = needle.isEmpty ? database.schemas : database.schemas.compactMap { filtered($0, needle) }
            if !needle.isEmpty, schemas.isEmpty { return nil }
            // No level of its own for a schema that is the only one (whatever the filter leaves of it).
            let fold = database.schemas.count == 1 ? database.schemas[0].name : nil
            return CatalogNode(kind: .database(isMain: database.isMain, isReadOnly: database.isReadOnly, path: database.path), name: database.name,
                               detail: database.isReadOnly ? "read-only" : nil, path: [database.name], parent: nil,
                               isCurrent: database.name == current?.database, foldedSchema: fold) { parent in
                if fold != nil { return schemas.first.map { tables(of: $0, under: parent) } ?? [] }
                return schemas.map { schema in
                    CatalogNode(kind: .schema, name: schema.name, detail: schema.tables.isEmpty ? nil : Words.count(schema.tables.count),
                                path: parent.path + [schema.name], parent: parent,
                                isCurrent: database.name == current?.database && schema.name == current?.schema) { tables(of: schema, under: $0) }
                }
            }
        }
    }

    /// The rows of a schema's tables and views, under the schema's row or, folded, the database's.
    private static func tables(of schema: CatalogSchema, under parent: CatalogNode) -> [CatalogNode] {
        let prefix = parent.schemaPath ?? parent.path + [schema.name]
        return schema.tables.map { table in
            CatalogNode(kind: table.kind == .view ? .view : .table, name: table.name, detail: table.estimatedRowCount.map(Words.compact),
                        path: prefix + [table.name], parent: parent, table: table) { parent in
                table.columns.map { column in
                    CatalogNode(kind: .column(column.typeClass), name: column.name, detail: shortType(column.typeName),
                                path: parent.path + [column.name], parent: parent) { _ in [] }
                }
            }
        }
    }

    /// The rows that stand for schemas under a database's row: its children, or itself when
    /// its only schema is folded into it.
    public static func schemaRows(of database: CatalogNode) -> [CatalogNode] {
        database.foldedSchema != nil ? [database] : database.children
    }

    private static func filtered(_ schema: CatalogSchema, _ needle: String) -> CatalogSchema? {
        let tables = schema.tables.compactMap { table -> CatalogTable? in
            if table.name.lowercased().contains(needle) { return table }
            let columns = table.columns.filter { $0.name.lowercased().contains(needle) }
            guard !columns.isEmpty else { return nil }
            var copy = table
            copy.columns = columns
            return copy
        }
        return tables.isEmpty ? nil : CatalogSchema(name: schema.name, tables: tables)
    }

    /// A type as a badge takes it: "STRUCT(city VARCHAR, zip VARCHAR)" is "STRUCT", a long
    /// "TIMESTAMP WITH TIME ZONE" is "TIMESTAMPTZ", lists keep their brackets.
    public static func shortType(_ type: String) -> String {
        var suffix = ""
        var base = type
        while base.hasSuffix("[]") { base.removeLast(2); suffix += "[]" }
        let upper = base.uppercased()
        if upper == "TIMESTAMP WITH TIME ZONE" { return "TIMESTAMPTZ" + suffix }
        if upper == "TIME WITH TIME ZONE" { return "TIMETZ" + suffix }
        if let open = base.firstIndex(of: "("), !upper.hasPrefix("DECIMAL"), !upper.hasPrefix("NUMERIC") {
            return String(base[..<open]) + suffix
        }
        return base + suffix
    }

    /// The nodes of `roots` whose paths are in `paths` (the rows that were open before a new
    /// snapshot came), parents before children.
    public static func nodes(at paths: Set<[String]>, in roots: [CatalogNode]) -> [CatalogNode] {
        var found: [CatalogNode] = []
        func visit(_ node: CatalogNode) {
            guard paths.contains(node.path) else { return }
            found.append(node)
            for child in node.children where child.isExpandable { visit(child) }
        }
        roots.forEach(visit)
        return found
    }
}
