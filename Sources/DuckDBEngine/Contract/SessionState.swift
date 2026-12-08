// What a session has set up beside its window's own database (attached databases, the current
// database, settings, variables, loaded extensions), as a value: to keep with the tabs' texts
// and put back after a restart (`Instance.restore`, `Session.restore`), and as SQL for the
// command line client when the window switches to the terminal (`SessionState.script`).
import Foundation

/// The state of one session and of the instance around it, read back through DuckDB's system
/// functions. The window's own database is not part of it (the window opens it). Temporary
/// tables, views and macros, an open transaction, secrets that are not persistent and what a
/// database in memory holds are never part of it either: `notCarried` names each one there is.
public struct SessionState: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    /// The version of this format. A state of a newer version than `currentVersion` is not restored.
    public var version: Int

    public struct Attachment: Codable, Sendable, Equatable {
        /// The name the database is attached under.
        public var name: String
        /// A file's absolute path, or what was given to ATTACH (a URL, "md:...", a connection string).
        /// A connection string can contain a password: keep a stored state as private as the
        /// user's files (the script as well).
        public var path: String
        /// DuckDB's word for the kind of database: "duckdb", "sqlite", "postgres", ...
        public var type: String
        public var readOnly: Bool
        /// What `duckdb_databases()` says about the options it was attached with (block size,
        /// storage version). For information: they are properties of the file and are not
        /// given again when it is attached again.
        public var options: [String: String]
        /// Not a file on this Mac: a URL, a server, anything that is not of type duckdb or
        /// sqlite. Restored only when the caller allows it (`RemoteRestore`).
        public var isRemote: Bool
        public init(name: String, path: String, type: String = "duckdb", readOnly: Bool = false, options: [String: String] = [:], isRemote: Bool = false) {
            self.name = name; self.path = path; self.type = type; self.readOnly = readOnly; self.options = options; self.isRemote = isRemote
        }
    }
    public struct Setting: Codable, Sendable, Equatable {
        public var name: String
        public var value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }
    public struct Variable: Codable, Sendable, Equatable {
        public var name: String
        /// The type as DuckDB names it, and the value as text that casts back to exactly the
        /// value (checked when the state is captured); `nil` for NULL.
        public var type: String
        public var text: String?
        public init(name: String, type: String, text: String?) { self.name = name; self.type = type; self.text = text }
    }
    public struct PreparedStatement: Codable, Sendable, Equatable {
        public var name: String
        public var sql: String
        public init(name: String, sql: String) { self.name = name; self.sql = sql }
    }
    /// Something the session has that is not in the state.
    public struct Omission: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case memoryDatabase, encryptedDatabase, memoryDatabaseContents
            case temporaryTable, temporaryView, temporaryMacro
            case openTransaction, temporarySecret, variable, setting
            /// (A kind that a later build wrote: its name and reason are still told; it counts as a setting here.
            /// A state that cannot be read would take the whole session with it.)
            public init(from decoder: Decoder) throws { self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .setting }
        }
        public var kind: Kind
        public var name: String
        /// A sentence for the user.
        public var reason: String
        public init(kind: Kind, name: String, reason: String) { self.kind = kind; self.name = name; self.reason = reason }
    }

    // Of the instance: the same for all its sessions.
    /// Extensions that are loaded and not built into DuckDB, by name. (They are installed in
    /// the extension directory, which the app shares with the command line client.)
    public var extensions: [String]
    /// The instance's extension directory when it is not DuckDB's own (`InstanceOptions`):
    /// the command line client has to be told. Not used by `restore`.
    public var extensionDirectory: String?
    /// In the order they were attached.
    public var attachments: [Attachment]
    /// Settings whose value for the whole instance is not DuckDB's default (SET GLOBAL).
    public var globalSettings: [Setting]

    // Of the session.
    /// Settings whose value in this session differs from the instance's (SET).
    public var settings: [Setting]
    public var currentDatabase: String?
    public var currentSchema: String?
    /// The search path, when it is more than the current database and schema; else `nil`.
    public var searchPath: String?
    public var variables: [Variable]
    public var preparedStatements: [PreparedStatement]

    public var notCarried: [Omission]

    public init(version: Int = SessionState.currentVersion, extensions: [String] = [], extensionDirectory: String? = nil, attachments: [Attachment] = [],
                globalSettings: [Setting] = [], settings: [Setting] = [], currentDatabase: String? = nil, currentSchema: String? = nil, searchPath: String? = nil,
                variables: [Variable] = [], preparedStatements: [PreparedStatement] = [], notCarried: [Omission] = []) {
        self.version = version; self.extensions = extensions; self.extensionDirectory = extensionDirectory; self.attachments = attachments
        self.globalSettings = globalSettings; self.settings = settings; self.currentDatabase = currentDatabase; self.currentSchema = currentSchema
        self.searchPath = searchPath; self.variables = variables; self.preparedStatements = preparedStatements; self.notCarried = notCarried
    }

    /// Nothing to put back (whatever is in `notCarried`).
    public var isEmpty: Bool {
        extensions.isEmpty && attachments.isEmpty && globalSettings.isEmpty && settings.isEmpty && searchPath == nil
            && variables.isEmpty && preparedStatements.isEmpty && currentDatabase == nil
    }
}

/// One statement of a `SessionStateScript`.
public struct SessionStateStatement: Sendable, Equatable {
    public enum Kind: String, Sendable { case `extension`, setting, attachment, currentDatabase, variable, preparedStatement }
    public var kind: Kind
    /// What it is about: the extension, setting, database, variable.
    public var name: String
    /// One SQL statement, without the semicolon.
    public var sql: String
    public init(kind: Kind, name: String, sql: String) { self.kind = kind; self.name = name; self.sql = sql }
}

/// A state as SQL that DuckDB's command line client accepts, in an order that works:
/// extensions, settings, attached databases, the current database, variables, prepared statements.
public struct SessionStateScript: Sendable, Equatable {
    public var statements: [SessionStateStatement]
    public var notCarried: [SessionState.Omission]
    public init(statements: [SessionStateStatement], notCarried: [SessionState.Omission]) { self.statements = statements; self.notCarried = notCarried }
    /// All of it, one statement per line, each with its semicolon.
    public var sql: String { statements.map { $0.sql + ";\n" }.joined() }
    /// The text of a file for `duckdb -init`: the statements after `.bail off`. Without that
    /// line the client EXITS at the first statement of an init file that fails (measured
    /// with 2.0.1; the same for `-cmd`), and one database that cannot be attached any more
    /// would cost the user the terminal. With it, the error is printed and the rest is done.
    /// Mind that ATTACH creates a file that is not there (unless READ_ONLY): leave out
    /// attachments whose file is gone before asking for the script.
    public var initFileText: String { ".bail off\n" + sql }
}

public extension SessionState {
    private static func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''", options: .literal) + "'" }
    private static func identifier(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\"" }

    /// The ATTACH statement of one attachment.
    static func attachSQL(_ attachment: Attachment) -> String {
        var options: [String] = []
        if attachment.type.lowercased() != "duckdb" { options.append("TYPE " + attachment.type) }
        if attachment.readOnly { options.append("READ_ONLY") }
        return "ATTACH " + literal(attachment.path) + " AS " + identifier(attachment.name) + (options.isEmpty ? "" : " (" + options.joined(separator: ", ") + ")")
    }
    static func settingSQL(_ setting: Setting, global: Bool) -> String { "SET " + (global ? "GLOBAL " : "") + setting.name + " = " + literal(setting.value) }
    static func variableSQL(_ variable: Variable) -> String {
        "SET VARIABLE " + identifier(variable.name) + " = CAST(" + (variable.text.map(literal) ?? "NULL") + " AS " + variable.type + ")"
    }
    /// USE, or the search path when there is more to it; `nil` when the state has neither.
    var currentDatabaseSQL: String? {
        if let searchPath { return "SET search_path = " + SessionState.literal(searchPath) }
        guard let currentDatabase else { return nil }
        return "USE " + SessionState.identifier(currentDatabase) + (currentSchema.map { "." + SessionState.identifier($0) } ?? "")
    }

    /// The state as statements for the command line client, started on the window's own
    /// database. Everything is in it, remote databases too: leave out what is not wanted
    /// before asking (`attachments.removeAll { $0.isRemote }`).
    var script: SessionStateScript {
        var out: [SessionStateStatement] = []
        if let extensionDirectory {
            out.append(SessionStateStatement(kind: .setting, name: "extension_directory", sql: "SET extension_directory = " + SessionState.literal(extensionDirectory)))
        }
        for name in extensions { out.append(SessionStateStatement(kind: .extension, name: name, sql: "LOAD " + SessionState.identifier(name))) }
        for setting in globalSettings { out.append(SessionStateStatement(kind: .setting, name: setting.name, sql: SessionState.settingSQL(setting, global: true))) }
        for setting in settings { out.append(SessionStateStatement(kind: .setting, name: setting.name, sql: SessionState.settingSQL(setting, global: false))) }
        for attachment in attachments { out.append(SessionStateStatement(kind: .attachment, name: attachment.name, sql: SessionState.attachSQL(attachment))) }
        if let sql = currentDatabaseSQL { out.append(SessionStateStatement(kind: .currentDatabase, name: currentDatabase ?? "", sql: sql)) }
        for variable in variables { out.append(SessionStateStatement(kind: .variable, name: variable.name, sql: SessionState.variableSQL(variable))) }
        for prepared in preparedStatements {
            out.append(SessionStateStatement(kind: .preparedStatement, name: prepared.name, sql: "PREPARE " + SessionState.identifier(prepared.name) + " AS " + prepared.sql))
        }
        return SessionStateScript(statements: out, notCarried: notCarried)
    }
}

/// Whether `Instance.restore` attaches what is not a file on this Mac.
public enum RemoteRestore: Sendable, Equatable {
    /// Everything: the user attached it before. Uses the network.
    case all
    /// Files on this Mac only; the rest is reported as `.skipped`.
    case localOnly
    /// The same as `.localOnly`, reported as `.needsConsent`: ask, then call `restore` again
    /// with `.all` (what is attached already is left alone).
    case ask
}

/// What became of one part of a state.
public struct RestoreItem: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case restored
        /// With DuckDB's message, or the engine's (the file is gone, it is open in another window).
        case failed(String)
        /// Left out on purpose, with the reason.
        case skipped(String)
        /// A remote database, and the caller said `.ask`.
        case needsConsent
        /// The restore was cancelled before its turn.
        case cancelled
    }
    public var kind: SessionStateStatement.Kind
    public var name: String
    public var outcome: Outcome
    public init(kind: SessionStateStatement.Kind, name: String, outcome: Outcome) { self.kind = kind; self.name = name; self.outcome = outcome }
}

public struct RestoreReport: Sendable, Equatable {
    public var items: [RestoreItem]
    public init(items: [RestoreItem] = []) { self.items = items }
    public var failed: [RestoreItem] { items.filter { if case .failed = $0.outcome { return true }; return false } }
    public var needingConsent: [RestoreItem] { items.filter { $0.outcome == .needsConsent } }
}

/// What `Instance.restoreEvents()` tells while the instance puts a state back.
public enum RestoreEvent: Sendable, Equatable {
    /// A restore began; the names of the databases it is going to attach.
    case started(attachments: [String])
    /// One part is done, one way or another.
    case item(RestoreItem)
    /// The restore ended (also when it was cancelled); its whole report.
    case finished(RestoreReport)
}

/// What `Instance.saveDatabase` did.
public struct SaveOutcome: Sendable, Equatable {
    /// The file that was written.
    public var file: URL
    public var byteSize: Int
    /// What is in the database and did not arrive in the file, a sentence each; empty in the
    /// usual case. (Checked after the copy: the numbers of tables, views, indexes, sequences
    /// and where they stand, macros, types, schemas, and the rows of every table.)
    public var notCarried: [String]
    public init(file: URL, byteSize: Int, notCarried: [String] = []) { self.file = file; self.byteSize = byteSize; self.notCarried = notCarried }
}

/// A database file for a window that has no file of the user's: see `Engine.newScratchDatabase()`.
public struct ScratchDatabase: Sendable, Equatable {
    /// What the database is called in SQL: the file's name without ".duckdb".
    public var name: String { file.deletingPathExtension().lastPathComponent }
    public var file: URL
    public var modified: Date
    /// The file and what DuckDB keeps beside it (write-ahead log, temporary files).
    public var byteSize: Int
    /// Open in an instance of this engine right now.
    public var isOpen: Bool
    public init(file: URL, modified: Date, byteSize: Int, isOpen: Bool) { self.file = file; self.modified = modified; self.byteSize = byteSize; self.isOpen = isOpen }
}
