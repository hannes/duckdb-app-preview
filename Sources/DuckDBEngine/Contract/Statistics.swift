// Statistics of the columns of a result, extensions, the operators of a finished statement.
import Foundation

// MARK: column statistics

/// Which rows the statistics were computed on. Show it next to the numbers.
public enum StatisticsBasis: Sendable, Equatable {
    /// All rows of a complete result: "exact, 1,234,567 rows".
    case allRows(Int)
    /// All rows that are held of a result that was cut (a preview): "first 1,000 rows".
    case firstRows(Int)
    /// A random sample of a large result: "sample of 100,000 of 80,000,000 rows".
    case sample(rows: Int, of: Int)
}

/// Stage 1, for every column.
public struct ColumnSummary: Sendable, Equatable {
    /// Index into `ResultHandle.columns`.
    public var column: Int
    /// Rows looked at (the basis).
    public var rowCount: Int
    public var nullCount: Int
    /// The number of different values, approximately (HyperLogLog; a few percent off).
    public var approximateDistinctCount: Int
    /// True when `approximateDistinctCount` is the number of different values, counted, not
    /// an estimate: for a result that was read whole and is not too large to count (up to
    /// `ColumnSummary.exactDistinctRowLimit` rows; counting the different values of every
    /// column of a larger one costs seconds of every core). Then there is no "about" to say.
    public var isDistinctCountExact: Bool
    public static let exactDistinctRowLimit = 100_000
    /// Smallest and largest value as display text; `nil` for types without an order (nested)
    /// and for columns that are all NULL.
    public var minimum: String?
    public var maximum: String?
    /// Numbers only.
    public var mean: Double?

    public var nullFraction: Double { rowCount == 0 ? 0 : Double(nullCount) / Double(rowCount) }

    public init(column: Int, rowCount: Int, nullCount: Int, approximateDistinctCount: Int, minimum: String? = nil, maximum: String? = nil, mean: Double? = nil,
                isDistinctCountExact: Bool = false) {
        self.isDistinctCountExact = isDistinctCountExact
        self.column = column
        self.rowCount = rowCount
        self.nullCount = nullCount
        self.approximateDistinctCount = approximateDistinctCount
        self.minimum = minimum
        self.maximum = maximum
        self.mean = mean
    }
}

/// Stage 2, for number and temporal columns: bins of equal width from minimum to maximum.
public struct ColumnHistogram: Sendable, Equatable {
    public struct Bin: Sendable, Equatable {
        /// The bin holds values up to and including this bound (and above the previous bin's).
        /// A number for number columns; seconds since 1970 for dates and timestamps.
        public var upperBound: Double
        /// The bound as display text ("2024-03-01", "12.5").
        public var label: String
        public var count: Int
        public init(upperBound: Double, label: String, count: Int) {
            self.upperBound = upperBound
            self.label = label
            self.count = count
        }
    }
    public var column: Int
    public var bins: [Bin]
    /// Where the first bin begins, as display text: the smallest value that has a place (a column may also hold
    /// infinite values and values that are no number, which are in no bin). `nil` where the engine does not say.
    public var lowLabel: String?
    public init(column: Int, bins: [Bin], lowLabel: String? = nil) {
        self.column = column
        self.bins = bins
        self.lowLabel = lowLabel
    }
}

/// Stage 3, for text, boolean and other columns with repeated values: the most frequent ones.
public struct ColumnTopValues: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        /// `nil` is NULL.
        public var value: String?
        public var count: Int
        public init(value: String?, count: Int) {
            self.value = value
            self.count = count
        }
    }
    public var column: Int
    /// Most frequent first.
    public var entries: [Entry]
    /// Rows whose value is not among `entries`.
    public var otherCount: Int
    public init(column: Int, entries: [Entry], otherCount: Int) {
        self.column = column
        self.entries = entries
        self.otherCount = otherCount
    }
}

/// The statistics of one result, in three stages of rising cost. Each stage is one pass over
/// the result on a connection of its own (it does not wait for the session that produced the
/// result and does not hold it up). Ask for them in order and fill the cards in as each
/// arrives. Results are remembered: a second call returns at once.
///
/// Measured on 10 million rows with 12 columns: summary 63 ms, all histograms 82 ms, top
/// values 7 to 65 ms per column.
public protocol ColumnStatistics: AnyObject, Sendable {
    /// Which rows the numbers are about.
    var basis: StatisticsBasis { get }
    /// Stage 1: one entry per column of the result.
    func summary() async throws -> [ColumnSummary]
    /// Stage 2: one entry per number or temporal column that has values.
    func histograms(binCount: Int) async throws -> [ColumnHistogram]
    /// The same for some columns only (by index): the ones on screen. A result can have
    /// thousands of columns; what was computed is kept, so asking column by column as the
    /// grid scrolls costs nothing twice. A column whose values cannot be put in bins (one
    /// whose values DuckDB cannot convert) has none, and does not cost the others theirs.
    func histograms(binCount: Int, columns: [Int]) async throws -> [ColumnHistogram]
    /// Stage 3: one entry per column for which most-frequent values make sense (text, boolean,
    /// enum, and numbers with few distinct values).
    func topValues(limit: Int) async throws -> [ColumnTopValues]
    /// Interrupts the stage that is running; its call throws `CancellationError`. Call it when
    /// the result leaves the screen.
    func cancel()
}

public extension ColumnStatistics {
    func histograms(binCount: Int, columns: [Int]) async throws -> [ColumnHistogram] {
        try await histograms(binCount: binCount).filter { columns.contains($0.column) }
    }
}

// MARK: extensions

public struct ExtensionInfo: Sendable, Equatable {
    public enum State: String, Sendable {
        /// Part of the app's engine; always there, cannot be removed or updated on its own.
        case builtIn
        /// Installed and loaded into this instance.
        case loaded
        /// Installed (the file is in the extension directory), not loaded.
        case installed
        /// Known to DuckDB, not installed.
        case available
    }
    public var name: String
    public var description: String
    public var state: State
    /// The version of the installed file; `nil` when not installed.
    public var version: String?
    /// Where it was installed from: "core", "community", or a URL or path. `nil` when not
    /// installed or built in.
    public var source: String?
    public var aliases: [String]
    public init(name: String, description: String, state: State, version: String? = nil, source: String? = nil, aliases: [String] = []) {
        self.name = name
        self.description = description
        self.state = state
        self.version = version
        self.source = source
        self.aliases = aliases
    }
}

public struct ExtensionUpdate: Sendable, Equatable {
    public var name: String
    /// True when a newer file was installed. It is used from the next start of the instance on
    /// if the extension is loaded already.
    public var updated: Bool
    public var previousVersion: String?
    public var currentVersion: String?
    /// DuckDB's own word for what happened: "UPDATED", "NO_UPDATE_AVAILABLE", "NOT_A_REPOSITORY", ...
    public var result: String
    public init(name: String, updated: Bool, previousVersion: String?, currentVersion: String?, result: String) {
        self.name = name
        self.updated = updated
        self.previousVersion = previousVersion
        self.currentVersion = currentVersion
        self.result = result
    }
}

/// The extensions of DuckDB's core repository. They are installed into DuckDB's own extension
/// directory, which the command line client of the same version shares: what one installs the
/// other sees. Extensions installed there from elsewhere (the community repository, a file)
/// are listed with their source and can be loaded and updated; the app does not offer to
/// install new ones from there.
///
/// Installing and updating use the network. Each call runs on a connection of its own.
public protocol Extensions: AnyObject, Sendable {
    /// Every extension DuckDB knows: built in, installed, available. Sorted by name.
    func list() async throws -> [ExtensionInfo]
    /// Downloads and installs from the core repository. Does not load.
    func install(_ name: String) async throws
    /// Loads an installed extension into this instance.
    func load(_ name: String) async throws
    /// Looks for a newer file of one installed extension and installs it. (DuckDB has no way
    /// to only look: `UPDATE EXTENSIONS` is the one statement there is, and it updates.)
    func update(_ name: String) async throws -> ExtensionUpdate
    /// The same for every installed extension.
    func updateAll() async throws -> [ExtensionUpdate]
    /// Interrupts an install, load or update that is running; its call throws `CancellationError`.
    func cancel()
}

/// Extensions that were installed or loaded since the engine last looked. See `Instance.extensionChanges()`.
public struct ExtensionChange: Sendable, Equatable {
    /// Extensions that are installed now and were not before (downloaded by DuckDB because a
    /// statement needed them, or installed by INSTALL), with their version and source.
    public var installed: [ExtensionInfo]
    /// Extensions that are loaded now and were not before. An extension that was installed
    /// and loaded in one go is in both lists.
    public var loaded: [ExtensionInfo]
    /// The statement after which the change was seen, as it was passed to the session; `nil`
    /// when the change came from the `Extensions` functions (somebody pressed Install) or
    /// cannot be attributed. For a banner: show one when this is not nil.
    public var statement: String?
    public init(installed: [ExtensionInfo], loaded: [ExtensionInfo], statement: String?) {
        self.installed = installed
        self.loaded = loaded
        self.statement = statement
    }
}

// MARK: operators

/// One operator of a finished statement, with its inputs as children.
public struct OperatorProfile: Sendable, Equatable {
    /// "HASH_JOIN", "SEQ_SCAN", "HASH_GROUP_BY", ...
    public var name: String
    /// Seconds spent in this operator, summed over all threads.
    public var seconds: Double
    /// Rows the operator produced.
    public var rows: Int
    /// Rows a scan read before filtering; `nil` for other operators.
    public var rowsScanned: Int?
    /// What DuckDB says about the operator, by its own names: "Table", "Type", "Join Type",
    /// "Conditions", "Filters", "Projections", "Groups", "Aggregates", "Order By", ... Which
    /// keys there are depends on the operator and on the DuckDB version: show what is there.
    public var details: [String: String]
    public var children: [OperatorProfile]
    /// The number of rows the planner expected the operator to produce, when it says so:
    /// beside `rows`, it shows where an estimate was far off.
    public var estimatedRows: Int?
    /// Bytes of the rows the operator produced.
    public var bytes: Int?

    public init(name: String, seconds: Double, rows: Int, rowsScanned: Int? = nil, details: [String: String] = [:], children: [OperatorProfile] = [],
                estimatedRows: Int? = nil, bytes: Int? = nil) {
        self.name = name
        // (What is no time counts as none: shares and totals are made of these.)
        self.seconds = seconds.isFinite ? max(0, seconds) : 0
        self.rows = rows
        self.rowsScanned = rowsScanned
        self.details = details
        self.children = children
        self.estimatedRows = estimatedRows
        self.bytes = bytes
    }
}

/// How the statement that produced a result was executed: its operators with times and row
/// counts, and its figures as a whole. Every result has one (`ResultHandle.profile`),
/// previews included.
public struct ResultProfile: Sendable, Equatable {
    /// The operators of the statement as the user wrote it; what the engine itself put around
    /// it (the table of the result store, the row limit of a preview) is left out.
    public var operators: OperatorProfile
    public var statistics: RunStatistics?
    /// True for a preview: the statement ran with a row limit on top (`rowLimit`), so DuckDB
    /// may have stopped early or planned differently (a sort becomes a top-N). Times and row
    /// counts are those of the preview, not of the statement run in full: say so.
    public var isPreview: Bool
    /// The row limit of the preview; `nil` for a statement that was run in full.
    public var rowLimit: Int?

    public init(operators: OperatorProfile, statistics: RunStatistics?, isPreview: Bool, rowLimit: Int?) {
        self.operators = operators
        self.statistics = statistics
        self.isPreview = isPreview
        self.rowLimit = rowLimit
    }
}

/// The figures of a finished statement as a whole, beside its operators (`Session.lastProfile()`).
public struct RunStatistics: Sendable, Equatable {
    /// Wall-clock seconds DuckDB measured for the statement.
    public var seconds: Double?
    /// Seconds of processor time over all threads.
    public var cpuSeconds: Double?
    /// Seconds threads spent waiting (blocked) rather than working.
    public var blockedSeconds: Double?
    /// Rows the statement returned.
    public var rowsReturned: Int?
    /// Every figure DuckDB reported for the statement, by DuckDB's own names
    /// ("latency", "cpu_time", "rows_returned", "system_peak_buffer_memory", ...), as text.
    /// Names and choice follow the DuckDB version: for a list of "everything", not for logic.
    public var metrics: [String: String]

    public init(seconds: Double? = nil, cpuSeconds: Double? = nil, blockedSeconds: Double? = nil, rowsReturned: Int? = nil, metrics: [String: String] = [:]) {
        self.seconds = seconds
        self.cpuSeconds = cpuSeconds
        self.blockedSeconds = blockedSeconds
        self.rowsReturned = rowsReturned
        self.metrics = metrics
    }
}

/// One pipeline of a running statement: a chain of operators that rows flow through without
/// stopping, from a source (a scan, or the result of an earlier pipeline) to a sink (the build
/// side of a join, an aggregation, a sort, the result). `Session.pipelineProgress()` returns
/// all pipelines of the statement; together they are a graph: a pipeline can start only when
/// the pipelines in `dependsOn` are finished.
///
/// In practice the graph is close to a tree but not always one: a pipeline usually has one
/// dependent (the pipeline that reads what it built), but it can have several dependencies
/// (a join probe waits for every build side) and, with common table expressions and unions,
/// several dependents. To draw it: the pipeline nobody depends on (the one that ends in the
/// result) is the root, dependencies are its children, and a pipeline that several others
/// depend on is drawn once and pointed to.
///
/// RESERVED. DuckDB 2.0 has no public interface for this, and the engine uses public
/// interfaces only: the real engine always returns `nil`. The type stands for the day DuckDB
/// offers one (ARCHITECTURE.md, "Wanted from DuckDB"). The mock returns a small graph while a
/// slow statement runs only when `MockEngine.showsPipelineProgress` is switched on, for
/// trying a view out; the shipped interface must not depend on it.
public struct PipelineProgress: Sendable, Equatable {
    public enum State: String, Sendable {
        /// Not started: it waits for the pipelines it depends on.
        case waiting
        case running
        case finished
    }
    /// The number of the pipeline within the statement; stable while the statement runs.
    /// `dependsOn` refers to these numbers.
    public var index: Int
    /// 0...1; `nil` when the pipeline's source cannot say.
    public var fraction: Double?
    /// The operators of the pipeline from its source to its sink: "SEQ_SCAN", "HASH_JOIN", ...
    public var operators: [String]
    public var isFinished: Bool
    /// The pipelines that must be finished before this one starts.
    public var dependsOn: [Int]
    public var state: State
    /// Pipelines with the same number here belong together (DuckDB builds them as one group:
    /// the pipelines of one side of a join or one branch of a union); `nil` when not known.
    public var group: Int?
    /// A few words about each operator, parallel to `operators`: the table of a scan, the
    /// kind and condition of a join; `nil` where there is nothing short to say.
    public var operatorDetails: [String?]
    /// Rows that have passed the pipeline's source so far, when known.
    public var rows: Int?
    /// Where each operator is in the tree that `Session.lastProfile()` returns once the
    /// statement has finished, parallel to `operators`: the child indexes from the root
    /// (`[]` is the root, `[0, 1]` the second child of its first child); `nil` when not known.
    /// With it the pipelines view and the timed operator tree are one picture.
    public var profilePaths: [[Int]?]

    public init(index: Int, fraction: Double?, operators: [String], isFinished: Bool, dependsOn: [Int] = [], state: State? = nil,
                group: Int? = nil, operatorDetails: [String?] = [], rows: Int? = nil, profilePaths: [[Int]?] = []) {
        self.index = index
        self.fraction = fraction
        self.operators = operators
        self.isFinished = isFinished
        self.dependsOn = dependsOn
        self.state = state ?? (isFinished ? .finished : .running)
        self.group = group
        self.operatorDetails = operatorDetails
        self.rows = rows
        self.profilePaths = profilePaths
    }
}
