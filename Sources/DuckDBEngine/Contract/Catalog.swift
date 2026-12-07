// What is in an instance: databases, schemas, tables and views, columns. And suggestions.
import Foundation

public struct CatalogColumn: Sendable, Equatable {
    public var name: String
    public var typeName: String
    public var typeClass: ColumnClass
    public var isNullable: Bool
    /// What COMMENT ON COLUMN said, if anything.
    public var comment: String?
    public init(name: String, typeName: String, typeClass: ColumnClass, isNullable: Bool = true, comment: String? = nil) {
        self.comment = comment
        self.name = name
        self.typeName = typeName
        self.typeClass = typeClass
        self.isNullable = isNullable
    }
}

/// A parameter of a function: its name as DuckDB has it, and its type when DuckDB says one
/// (a macro's parameters have none).
public struct FunctionParameter: Sendable, Equatable {
    public var name: String
    public var type: String?
    public init(name: String, type: String? = nil) { self.name = name; self.type = type }
}

/// One way of calling a function.
public struct FunctionSignature: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case scalar, aggregate, table, macro, tableMacro, pragma }
    public var name: String
    public var kind: Kind
    /// The arguments by position, in order.
    public var parameters: [FunctionParameter]
    /// The type of any number of further arguments (`concat(value, ...)`: "ANY"); `nil` when there are none.
    public var varargs: String?
    /// For a table function: the arguments that are given by name (`header = true`).
    /// DuckDB lists them behind the positional ones without saying where they begin: they
    /// are told apart by what the ways of calling one function have in common at the end,
    /// and for a function with a single way by its being one that reads a file (first
    /// argument by position, the rest by name). Empty where that cannot be told.
    public var namedParameters: [FunctionParameter]
    public var returnType: String?
    public var description: String?
    public var examples: [String]
    public var schema: String
    /// The extension the function comes from, when DuckDB says.
    public var extensionName: String?

    public init(name: String, kind: Kind, parameters: [FunctionParameter] = [], varargs: String? = nil, namedParameters: [FunctionParameter] = [], returnType: String? = nil,
                description: String? = nil, examples: [String] = [], schema: String = "main", extensionName: String? = nil) {
        self.name = name; self.kind = kind; self.parameters = parameters; self.varargs = varargs; self.namedParameters = namedParameters
        self.returnType = returnType; self.description = description; self.examples = examples; self.schema = schema; self.extensionName = extensionName
    }

    /// `substr(string VARCHAR, start BIGINT) -> VARCHAR`
    public var display: String {
        var arguments = parameters.map { parameter in parameter.type.map { "\(parameter.name) \($0)" } ?? parameter.name }
        if let varargs { arguments.append("... \(varargs)") }
        if !namedParameters.isEmpty { arguments.append("[\(namedParameters.count) named]") }
        return "\(name)(\(arguments.joined(separator: ", ")))" + (returnType.map { " -> \($0)" } ?? "")
    }
}

public struct CatalogTable: Sendable, Equatable {
    public enum Kind: String, Sendable { case table, view }
    public var name: String
    public var kind: Kind
    public var columns: [CatalogColumn]
    /// DuckDB's estimate of the number of rows; `nil` for views.
    public var estimatedRowCount: Int?
    /// What COMMENT ON TABLE or COMMENT ON VIEW said, if anything.
    public var comment: String?
    public init(name: String, kind: Kind, columns: [CatalogColumn], estimatedRowCount: Int? = nil, comment: String? = nil) {
        self.comment = comment
        self.name = name
        self.kind = kind
        self.columns = columns
        self.estimatedRowCount = estimatedRowCount
    }
}

public struct CatalogSchema: Sendable, Equatable {
    public var name: String
    public var tables: [CatalogTable]
    public init(name: String, tables: [CatalogTable]) {
        self.name = name
        self.tables = tables
    }
}

public struct CatalogDatabase: Sendable, Equatable {
    public var name: String
    /// The file, or `nil` for a database in memory.
    public var path: String?
    public var isReadOnly: Bool
    /// The database the instance was opened with (the others were attached).
    public var isMain: Bool
    /// Every schema, empty ones included ("main" is always there).
    public var schemas: [CatalogSchema]
    public init(name: String, path: String?, isReadOnly: Bool, isMain: Bool, schemas: [CatalogSchema]) {
        self.name = name
        self.path = path
        self.isReadOnly = isReadOnly
        self.isMain = isMain
        self.schemas = schemas
    }
}

/// The catalog at one moment. Names are sorted (case-insensitively) at every level; the main
/// database comes first. DuckDB's own databases (`system`, `temp`), internal schemas and the
/// engine's result store are left out. Temporary tables of sessions are not in it.
public struct CatalogSnapshot: Sendable, Equatable {
    public var databases: [CatalogDatabase]
    public init(databases: [CatalogDatabase]) {
        self.databases = databases
    }
    public static let empty = CatalogSnapshot(databases: [])
}

public protocol Catalog: AnyObject, Sendable {
    /// Reads the catalog (measured: about 25 ms for 2,000 tables with 40,000 columns). Take a
    /// new one after a `RunOutcome` with `catalogMayHaveChanged`, and compare with `==`.
    func snapshot() async throws -> CatalogSnapshot

    /// A short text that is the same as long as the catalog is (the same databases, schemas,
    /// tables, views and columns with the same types): to find out whether a new snapshot is
    /// needed without taking one, for changes that no `RunOutcome` of this window announced
    /// (a statement in another window's session of the same instance, a table created by a
    /// script). About as costly as the query part of a snapshot, without building one.
    func fingerprint() async throws -> String

    /// The statement that would make a table or a view again, as DuckDB writes it (the `sql`
    /// of `duckdb_tables()` and `duckdb_views()`): CREATE TABLE with its columns and
    /// constraints, CREATE VIEW with its query. `nil` when there is no such table or view.
    /// Asked for one object at a time, when somebody wants to see it.
    func definition(database: String, schema: String, name: String) async throws -> String?

    /// What DuckDB says about the functions of a name (`duckdb_functions()`), one entry for
    /// each way of calling it: for a hover, for the hint while arguments are typed, for
    /// suggesting named arguments. Whatever the case of the name; empty when there is no such
    /// function. Functions of the instance (built in, of loaded extensions, macros of its
    /// databases); a temporary macro of one session is not among them.
    func functions(named name: String) async throws -> [FunctionSignature]

    /// Attaches another database file to the instance (`ATTACH`). `alias` nil lets DuckDB name
    /// it after the file. Throws `EngineError.alreadyOpen` when an instance of this engine has
    /// the file (as its own database or attached), `EngineError.sql` for DuckDB's own refusals.
    /// The same holds for an ATTACH statement that a session runs: it fails with an error that
    /// says so. And a file that is attached somewhere cannot be opened as a window's own
    /// database (`Engine.open` throws `alreadyOpen`; `Engine.openInstance(at:)` finds the
    /// instance that has it attached).
    func attach(_ file: URL, as alias: String?, readOnly: Bool) async throws

    /// Detaches a database that was attached (`DETACH`). The main database cannot be detached.
    func detach(_ name: String) async throws
}

// MARK: suggestions

public enum SuggestionKind: String, Sendable, CaseIterable {
    case keyword, table, view, column, function, tableFunction, type, schema, database, setting, pragma, file, directory, variable, other
}

public struct Suggestion: Sendable, Equatable {
    public var kind: SuggestionKind
    /// What the list shows.
    public var label: String
    /// What is put into the text in place of `replace` (quoted where an identifier needs it;
    /// may end in a space or an opening parenthesis).
    public var insertText: String
    /// The UTF-16 range of the text that `insertText` replaces: from the start of the word
    /// that is being typed to the cursor.
    public var replace: UTF16Range
    /// One line beside the label: a column's type and table, a function's signature.
    public var detail: String?
    /// A longer description (functions and settings have one in DuckDB).
    public var documentation: String?

    public init(kind: SuggestionKind, label: String, insertText: String, replace: UTF16Range, detail: String? = nil, documentation: String? = nil) {
        self.kind = kind
        self.label = label
        self.insertText = insertText
        self.replace = replace
        self.detail = detail
        self.documentation = documentation
    }
}

public extension Catalog {
    func fingerprint() async throws -> String { String(describing: try await snapshot()) }
    func definition(database: String, schema: String, name: String) async throws -> String? { nil }
    func functions(named name: String) async throws -> [FunctionSignature] { [] }
}

public protocol Completion: AnyObject, Sendable {
    /// Suggestions for the cursor at UTF-16 offset `cursor` of `text`, best first, at most
    /// `limit`. Only the text before the cursor decides. Fast enough for every keystroke
    /// (measured: median 0.3 ms, 14 ms with 2,000 tables); a newer call does not cancel an
    /// older one, so drop answers that arrive for a text that has changed.
    func suggestions(for text: String, cursor: Int, limit: Int) async -> [Suggestion]
}
