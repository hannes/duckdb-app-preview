// A session: one connection, one statement at a time; run, preview, check; results.
internal import CDuckDB
import Foundation

final class LocalSession: Session, @unchecked Sendable {
    let instance: LocalInstance
    let worker: Worker
    /// A transaction of a read-only run or a preview could not be ended (interrupts kept coming): the next
    /// statement ends it first. The worker's thread only.
    var guardLeftOpen = false
    /// This session's connection of the result store's instance: its results are written with it, on the session's queue.
    let store: NativeConnection
    let lock = NSLock()
    // What USE set, and a count of the statements that may have changed the session's state (LocalSessionState.swift).
    var database = ""
    var schema = "main"
    var revision = 0
    var waitingCapture: Task<SessionState, Error>?
    var currentDatabase: String { lock.withLock { database } }
    var currentSchema: String { lock.withLock { schema } }
    var stateRevision: Int { lock.withLock { revision } }
    /// Statements running or waiting.
    private var pending = 0
    private var inTransaction = false
    /// Set by interrupt() for the statement that is running; cleared when the next one starts.
    private var interruptRequested = false
    private var running = false
    private var closed = false
    /// Whether a read-only run looks at the statement before DuckDB does (LocalExploring.swift).
    /// Tests switch it off to see what DuckDB's read-only transaction refuses by itself.
    var readOnlyChecksText = true

    init(instance: LocalInstance, connection: NativeConnection, number: Int) throws {
        self.instance = instance
        worker = Worker(connection, label: "session\(number)")
        store = try instance.storeConnection()
        do {
            // Errors as JSON, for their position and class. Progress is only computed when the
            // progress bar is enabled; the engine never lets DuckDB print one.
            // Profiling without output: the operators of the last statement can be read afterwards
            // (lastProfile), for every kind of statement (the engine sends queries as CREATE TABLE AS).
            for setting in LocalSession.ownSettings { _ = try connection.execute(setting) }
            database = instance.databaseName
        } catch let error as NativeError {
            throw EngineError.failed(SQLErrorParser.parse(error.text, sql: "").description)
        }
    }

    /// What the database says about its functions, views and macros (PreviewRules.swift), as
    /// this session's connection sees it. On the session's queue only.
    private var rulesCache: (generation: Int, rules: PreviewRules)?
    func previewRules() -> PreviewRules {
        let generation = instance.catalogGeneration
        if let rulesCache, rulesCache.generation == generation { return rulesCache.rules }
        let rules = PreviewRules.read(worker.connection, syntax: instance.syntax)
        // (Rules that could not be read were kept, and with them every table function was unknown until the catalog
        // changed: after an interrupt at that moment no query with range() or read_csv() was previewed or run read-only.)
        if rules.isRead { rulesCache = (generation, rules) }
        return rules
    }

    /// What the engine needs of its sessions' connections. A statement of the user's can
    /// change any of them (SET errors_as_json = false, RESET, PRAGMA enable_profiling): they
    /// are set again after every statement that could have (`noteState`).
    static let ownSettings = ["SET errors_as_json = true", "SET enable_progress_bar = true", "SET enable_progress_bar_print = false",
                              "SET enable_profiling = 'no_output'", "SET profiling_coverage = 'ALL'"]

    var isBusy: Bool { lock.lock(); defer { lock.unlock() }; return pending > 0 }
    var isInTransaction: Bool { lock.lock(); defer { lock.unlock() }; return inTransaction }
    /// For tests: a statement has its turn (not one that still waits for it).
    var isRunningForTests: Bool { lock.lock(); defer { lock.unlock() }; return running }
    /// For tests: the statements that run or wait their turn.
    var waitingForTests: Int { lock.lock(); defer { lock.unlock() }; return pending }

    func interrupt() {
        lock.lock()
        let active = running
        if active { interruptRequested = true }
        // Previews that are waiting their turn are stale as well: they end as .interrupted when it comes.
        cancelPreviewsBelow = nextJob
        // A statement that waits its turn behind another statement that was run is stopped with it, and not begun.
        // (Behind a preview it is not: the preview gives way to it.)
        if active, runningIsRun { cancelRunsBelow = nextJob }
        lock.unlock()
        if active { worker.connection.interrupt() }
        releaseWaitingPipes()
    }

    /// The statement that is running may be waiting for a named pipe, where no interrupt reaches (WaitingPipes.swift).
    private func releaseWaitingPipes() {
        lock.lock()
        let job = runningJob, statement = running ? currentStatement : nil
        lock.unlock()
        guard let statement else { return }
        WaitingPipes.release(WaitingPipes.named(in: statement, syntax: instance.syntax)) { [weak self] in
            guard let self else { return false }
            // Asked again each time, under the lock (the statement cannot end, and the next one start, between the look
            // and the interrupt): DuckDB forgets an interrupt that came before it began with the statement, and the
            // open that is let go would then find the end of a file and nothing else.
            return self.lock.withLock {
                guard self.running, self.runningJob == job else { return false }
                self.worker.connection.interrupt()
                return true
            }
        }
    }
    /// Every call on the queue has a number, in the order of the calls.
    private var nextJob = 0
    private var runningJob = -1
    private var cancelPreviewsBelow = 0
    private var cancelRunsBelow = 0
    private var runningIsRun = false
    /// The preview whose time budget ran out while it was the one running.
    private var overBudgetJob = -1

    /// The time budget of the preview with this number is spent: interrupt it, if it is still
    /// the statement that is running. Called from a timer, so that a step of the statement
    /// that takes long by itself (measured: 250 ms for one step of a cross product) does not
    /// delay the interrupt. Under the lock: the statement cannot end, and the next one start,
    /// between the look and the interrupt.
    private func budgetSpent(job: Int) {
        lock.lock(); defer { lock.unlock() }
        guard running, runningJob == job else { return }
        overBudgetJob = job
        worker.connection.interrupt()
    }

    /// At exit: nothing more starts, and what runs is interrupted. Nothing is closed.
    func haltForExit() {
        lock.lock()
        closed = true
        if running { interruptRequested = true }
        lock.unlock()
        worker.connection.interrupt()
        releaseWaitingPipes()
    }

    func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        if running { interruptRequested = true }
        lock.unlock()
        worker.connection.interrupt()
        releaseWaitingPipes()
        // Behind whatever is running or waiting on this session.
        // (Not once the process is leaving: nothing is closed then, see `ExitGuard`.)
        // (The instance waits for it before it counts as closed: while a connection is open the database is, and its file.)
        let closing = instance.sessionsClosing
        closing.enter()
        worker.queue.async { [worker, store] in
            defer { closing.leave() }
            guard ExitGuard.shared.begin() else { return }
            defer { ExitGuard.shared.end() }
            worker.connection.close(); store.close()
        }
    }

    func lastProfile() async -> OperatorProfile? { lock.withLock { profile } }
    /// The operators of the last statement `run` completed; read right after it, on the session's queue.
    private var profile: OperatorProfile?
    private var statistics: RunStatistics?
    func lastRunStatistics() async -> RunStatistics? { lock.withLock { statistics } }
    /// Reads the profile of the statement that has just ended on this connection. A run's is
    /// also "the last one of the session"; a preview's belongs to its result only.
    @discardableResult
    private func keepProfile(previewLimit: Int? = nil) -> ResultProfile? {
        let read = worker.connection.profile()
        guard let plan = read.flatMap({ LocalSession.userPlan($0.operators, preview: previewLimit != nil) }) else {
            if previewLimit == nil { lock.withLock { profile = nil; statistics = read?.statistics } }
            return nil
        }
        if previewLimit == nil { lock.withLock { profile = plan; statistics = read?.statistics } }
        return ResultProfile(operators: plan, statistics: read?.statistics, isPreview: previewLimit != nil, rowLimit: previewLimit)
    }
    /// Without the operators the engine itself put on top (the table of the result store, the
    /// collector of the result, the row limit of a preview where DuckDB kept it as an
    /// operator of its own): what is left is the statement as the user wrote it.
    static func userPlan(_ node: OperatorProfile, preview: Bool) -> OperatorProfile? {
        let wrappers: Set<String> = ["QUERY", "", "EXECUTE", "CREATE_TABLE_AS", "BATCH_CREATE_TABLE_AS", "RESULT_COLLECTOR", "EXPLAIN_ANALYZE", "EXPLAIN"]
        var current = node
        while wrappers.contains(current.name), current.children.count == 1 { current = current.children[0] }
        if preview, ["LIMIT", "STREAMING_LIMIT"].contains(current.name), current.children.count == 1 { current = current.children[0] }
        return wrappers.contains(current.name) && current.children.isEmpty ? nil : current
    }

    func explain(_ statement: String, policy: PreviewPolicy) async -> OperatorProfile? {
        if statement.contains("\0") { return nil }
        let syntax = instance.syntax
        let statements = syntax.statements(in: statement)
        guard statements.count == 1, let span = statements.first else { return nil }
        switch syntax.kind(of: span.text) {
        case .select, .insert, .update, .delete, .merge: break
        default: return nil
        }
        if policy.remoteOrDenied(in: span.text, syntax: syntax) != nil { return nil }
        if isInTransaction && !instance.options.keepTransactionOnSyntaxErrors { return nil }
        return await enqueue(statement) { [self] _ in
            guard !isClosed, !previewRules().mustNotBeBound(span.text, policy: policy, syntax: syntax), foreignDatabase(usedBy: span.text) == nil,
                  let rows = try? worker.connection.execute("EXPLAIN (FORMAT JSON) \(span.text)") else { return nil }
            // One row: "physical_plan", and the plan as JSON: a list with the root operator.
            guard rows.columnCount >= 2, rows.rowCount >= 1, let json = rows.cell(0, 1)?.data(using: .utf8),
                  let list = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]], let root = list.first else { return nil }
            func node(_ object: [String: Any]) -> OperatorProfile {
                var details: [String: String] = [:]
                for (key, value) in object["extra_info"] as? [String: Any] ?? [:] {
                    if let text = value as? String { details[key] = text } else if let list = value as? [Any] { details[key] = list.map { "\($0)" }.joined(separator: "\n") } else { details[key] = "\(value)" }
                }
                let estimated = details.removeValue(forKey: "Estimated Cardinality").flatMap { Int($0) }
                return OperatorProfile(name: object["name"] as? String ?? "", seconds: 0, rows: 0, details: details,
                                       children: (object["children"] as? [[String: Any]] ?? []).map(node), estimatedRows: estimated)
            }
            return LocalSession.userPlan(node(root), preview: false)
        }
    }
    func pipelineProgress() -> [PipelineProgress]? { nil }

    // MARK: the queue

    /// Runs `body` on the session's queue as "the statement that is running". `ifCancelled`
    /// (previews have one, and runs, `isRun`) is the answer when `interrupt()` was called while it waited.
    private var currentStatement: String?
    func enqueue<T>(_ statement: String, ifCancelled: T? = nil, isRun: Bool = false, _ body: @escaping (_ job: Int) -> T) async -> T {
        let job: Int = lock.withLock {
            pending += 1
            nextJob += 1
            return nextJob - 1
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            worker.queue.async { [self] in
                lock.lock()
                if let ifCancelled, job < (isRun ? cancelRunsBelow : cancelPreviewsBelow) {
                    pending -= 1
                    lock.unlock()
                    continuation.resume(returning: ifCancelled)
                    return
                }
                running = true; runningJob = job; interruptRequested = false; currentStatement = statement; runningIsRun = isRun
                lock.unlock()
                if guardLeftOpen { endGuard() }
                let value = body(job)
                ExitGuard.shared.used()
                lock.lock(); running = false; pending -= 1; let statement = currentStatement; currentStatement = nil; lock.unlock()
                // DuckDB may have installed or loaded an extension for it (also for a PREPARE).
                instance.extensionWatcher.statementFinished(statement)
                instance.storeIsQuiet()
                continuation.resume(returning: value)
            }
        }
    }
    var wasInterrupted: Bool { lock.lock(); defer { lock.unlock() }; return interruptRequested }

    /// Ends the transaction a read-only run or a preview ran in (or tried to open: a BEGIN that an interrupt
    /// ended can have begun). An interrupt can end the ROLLBACK as well, and one after the other while
    /// interrupts keep coming: it is asked again, and what is still open then is ended before the next
    /// statement of this session, so that the session is never left inside a transaction nobody asked for.
    /// On the worker's thread only.
    /// Opens the transaction a read-only run or a preview runs in. `nil`: it is open. An interrupt that ends
    /// the BEGIN can leave a transaction begun: that one is to be ended like one that was opened.
    func beginGuard() -> NativeError? {
        do { _ = try worker.connection.execute("BEGIN TRANSACTION READ ONLY"); return nil } catch let error as NativeError {
            if SQLErrorParser.isInterrupt(error.text) { guardLeftOpen = true }
            return error
        } catch { return NativeError(text: "") }
    }

    func endGuard() {
        for _ in 0..<8 {
            do {
                _ = try worker.connection.execute("ROLLBACK")
                guardLeftOpen = false
                return
            } catch let error as NativeError {
                // (None open, or the connection is gone: nothing to end.)
                guard SQLErrorParser.isInterrupt(error.text) else { guardLeftOpen = false; return }
            } catch { guardLeftOpen = false; return }
        }
        guardLeftOpen = true
    }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed || instance.isClosed }

    /// The most a text value of a preview has (1 MiB): see `toStore`.
    static let previewTextBytes = 1 << 20

    /// DuckDB's C API takes a text up to its first NUL character: what is before it would run
    /// as if it were the whole statement. Such a text is refused, everywhere.
    static func nulError(in sql: String) -> SQLError? {
        let text = sql as NSString
        let place = text.range(of: "\0")
        guard place.location != NSNotFound else { return nil }
        return SQLError(kind: .syntax, type: "Parser", message: "The text contains a NUL character, which SQL cannot have.", range: place.location..<(place.location + 1))
    }

    static let closedError = SQLError(kind: .other, type: "", message: "The database connection is closed.")
    /// With less free than is to stay free, a result may still add this much to the result store: a count and a
    /// page of rows are kept on a disk that is nearly full, a result that grows is not.
    static let resultBytesWhenLow = 16 << 20
    private static let noRoomError = SQLError(kind: .resources, type: "Out of Disk Space",
                                              message: "There is too little free space on the disk to keep a result. Free some space, or write the result to a file on another disk with COPY.")
    private static let diskError = SQLError(kind: .resources, type: "Out of Disk Space",
                                            message: "The result was stopped: keeping it would leave too little free space on the disk. Add a LIMIT, aggregate, or write it to a file with COPY.")

    /// An ATTACH of a file that another instance of the engine has (its own database, or
    /// attached there): refused before DuckDB sees it, which would let both write the file.
    private func attachedElsewhere(_ statement: StatementSpan) -> SQLError? {
        let text = statement.text as NSString
        guard let literal = instance.syntax.tokens(in: statement.text).first(where: { $0.kind == .string }) else { return nil }
        var path = text.substring(with: NSRange(literal.range))
        guard path.count >= 2, path.hasPrefix("'") else { return nil }
        path = String(path.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        guard !path.isEmpty, !path.contains("://"), !path.hasPrefix(":"), !path.contains(":") || path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard instance.otherHolder(of: file) != nil else { return nil }
        let range = (literal.range.lowerBound + statement.range.lowerBound)..<(literal.range.upperBound + statement.range.lowerBound)
        return SQLError(kind: .io, type: "IO", message: "\(file.lastPathComponent) is open in another window of this app. A database file can be open in one place at a time.", range: range)
    }

    /// The error of a statement that was sent as `prefix + statement.text + ...`, with its range
    /// moved to where the statement stands in the caller's text.
    func sqlError(_ text: String, statement: StatementSpan, prefixBytes: Int = 0) -> SQLError {
        var error = SQLErrorParser.parse(text, sql: statement.text, sentPrefixBytes: prefixBytes)
        if let range = error.range {
            error.range = (range.lowerBound + statement.range.lowerBound)..<(range.upperBound + statement.range.lowerBound)
        }
        return error
    }

    // MARK: check

    func check(_ sql: String, policy: PreviewPolicy) async -> StatementCheck {
        let result = await checked(sql, policy: policy)
        if case .invalid(let error) = result { return .invalid(error.withLineContext(in: sql)) }
        return result
    }

    private func checked(_ sql: String, policy: PreviewPolicy) async -> StatementCheck {
        if let nul = LocalSession.nulError(in: sql) { return .invalid(nul) }
        let syntax = instance.syntax
        let statements = syntax.statements(in: sql)
        guard let statement = statements.first else { return .empty }
        func parsedOnly() -> StatementCheck {
            if var error = syntax.syntaxError(in: sql) {
                if error.range == nil { error.range = statement.range }
                return .invalid(error)
            }
            return .valid(kind: statements.count == 1 ? syntax.kind(of: statement.text) : .multi, columns: [])
        }
        // The parser only: for more than one statement; for statement kinds that act or look at
        // files when they are prepared (EXPORT creates its directory, ATTACH and COPY open their
        // files, INSTALL and LOAD act); for anything that names a remote source or a denied
        // function; and inside an open transaction unless errors of the binder leave it alone
        // (InstanceOptions.keepTransactionOnSyntaxErrors), since a failed PREPARE would end it.
        let bindsInTransaction = instance.options.keepTransactionOnSyntaxErrors
        if statements.count > 1 || (isInTransaction && !bindsInTransaction) || instance.isRestoring { return parsedOnly() }
        let kind = syntax.kind(of: statement.text)
        switch kind {
        case .select, .insert, .update, .delete, .merge, .create, .drop, .alter, .explain, .invalid: break
        default: return parsedOnly()
        }
        if policy.remoteOrDenied(in: statement.text, syntax: syntax) != nil { return parsedOnly() }
        return await enqueue(sql) { [self] _ in
            guard !isClosed else { return .invalid(LocalSession.closedError) }
            if isInTransaction && !bindsInTransaction { return parsedOnly() }
            // Binding must not reach the network or run anything: only what is known to be neither.
            if previewRules().mustNotBeBound(statement.text, policy: policy, syntax: syntax) || foreignDatabase(usedBy: statement.text) != nil { return parsedOnly() }
            do {
                let prepared = try worker.connection.prepare(statement.text)
                let columns = kind == .select ? zip(prepared.columnNames, prepared.columnTypes).map { name, type -> ResultColumn in
                    let typeName = typeName(type)
                    return ResultColumn(name: name, typeName: typeName, typeClass: columnClass(ofTypeNamed: typeName))
                } : []
                return .valid(kind: kind, columns: columns)
            } catch let error as NativeError {
                return .invalid(sqlError(error.text, statement: statement))
            } catch {
                return .invalid(LocalSession.closedError)
            }
        }
    }

    // MARK: run

    func run(_ sql: String, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        await run(sql, options: .standard, onProgress: onProgress)
    }

    func run(_ sql: String, options: RunOptions, onProgress: (@Sendable (QueryProgress) -> Void)?) async -> RunOutcome {
        let started = monotonicSeconds()
        let syntax = instance.syntax
        let statements = syntax.statements(in: sql)
        func outcome(_ status: RunOutcome.Status, _ kind: StatementKind) -> RunOutcome {
            var status = status
            var failed = false
            switch status {
            case .failed(let error): failed = true; status = .failed(error.withLineContext(in: sql))
            case .interrupted: failed = true
            default: break
            }
            return RunOutcome(status: status, kind: kind, elapsed: monotonicSeconds() - started, catalogMayHaveChanged: !failed && !options.readOnly && kind.mayChangeCatalog)
        }
        if let nul = LocalSession.nulError(in: sql) { return outcome(.failed(nul), .invalid) }
        guard let statement = statements.first else {
            return outcome(.failed(SQLError(kind: .syntax, type: "", message: "There is no statement to run.")), .invalid)
        }
        guard statements.count == 1 else {
            return outcome(.failed(SQLError(kind: .other, type: "", message: "run() takes one statement; this text has \(statements.count).", range: statements[1].range)), .multi)
        }
        let kind = syntax.kind(of: statement.text)
        return await enqueue(sql, ifCancelled: outcome(.interrupted, kind), isRun: true) { [self] _ in
            guard !isClosed else { return outcome(.failed(LocalSession.closedError), kind) }
            var lastReport = 0.0
            // What the result store holds before the statement, to say how much its result adds;
            // and the free space on its volume, which a result must not use up.
            let storeBefore = kind == .select ? instance.storeFileBytes : 0
            // (Less free than is to stay free before it begins: the result may be a small one. Next to nothing free:
            // not begun, for the store itself cannot be written to the end then.)
            let floor = instance.configuration.minimumFreeDiskSpace
            let noRoom = kind == .select && instance.freeDiskSpace < floor / 8
            var lowOnDisk = false
            let tick: () -> Bool = { [self] in
                if wasInterrupted { return false }
                let now = monotonicSeconds()
                if now - lastReport >= 0.1 {
                    lastReport = now
                    var added = 0
                    if kind == .select {
                        added = max(0, instance.storeFileBytes - storeBefore)
                        let free = instance.freeDiskSpace
                        if free < floor / 8 || (free < floor && added > LocalSession.resultBytesWhenLow) { lowOnDisk = true; return false }
                    }
                    if let onProgress {
                        let (percentage, done, total) = worker.connection.progress()
                        onProgress(QueryProgress(fraction: percentage < 0 ? nil : min(1, percentage / 100), rowsProcessed: done, totalRows: total, elapsed: now - started, resultBytes: added))
                    }
                }
                return true
            }
            var status: RunOutcome.Status
            if options.readOnly {
                status = noRoom ? .failed(LocalSession.noRoomError) : readOnly(statement, kind: kind, options: options, tick: tick)
                if lowOnDisk, case .interrupted = status { status = .failed(LocalSession.diskError) }
            } else if kind == .select {
                status = noRoom ? .failed(LocalSession.noRoomError) : query(statement, limit: nil, tick: tick)
                if lowOnDisk, case .interrupted = status { status = .failed(LocalSession.diskError) }
            } else if kind == .attach, let taken = attachedElsewhere(statement) {
                status = .failed(taken)
            } else {
                status = direct(statement, kind: kind, tick: tick)
            }
            let result = outcome(status, kind)
            if result.catalogMayHaveChanged { instance.catalogMayHaveChanged() }
            return result
        }
    }

    /// A query: its rows go to the result store. `limit` for a preview: that many rows at most.
    func query(_ statement: StatementSpan, limit: Int?, tick: @escaping () -> Bool, giveUp: (() -> Bool)? = nil) -> RunOutcome.Status {
        // Prepared as written first: errors come with their place in the user's own text, and
        // the names and types of the columns are the statement's own.
        let prepared: NativePrepared
        do { prepared = try worker.connection.prepare(statement.text) } catch let error as NativeError {
            // (Interrupted while it was prepared, where a file it names is opened and looked into: an interrupt, not a failure that says "Interrupted!".)
            if wasInterrupted || SQLErrorParser.isInterrupt(error.text) { return .interrupted }
            return .failed(sqlError(error.text, statement: statement))
        } catch { return .failed(LocalSession.closedError) }
        return toStore(statement, kind: .select, prepared: prepared, limit: limit, tick: tick, giveUp: giveUp)
    }

    /// Runs a statement on the session's connection and keeps the rows it returns, if it
    /// returns any, in a table of the result store: read chunk by chunk as DuckDB produces
    /// them and appended as they are (NativeStream.swift). Nothing is written in the user's
    /// database or transaction for it, and the store is not the user's to see.
    ///
    /// A query (`prepared` given) is sent as written, unless it has a row limit or a column of
    /// a type the store cannot have (then as a subquery, with those columns as text).
    ///
    /// `giveUp` (a preview has one) is asked before each chunk is kept: a chunk that DuckDB
    /// took long to make, past the preview's time, is dropped rather than written.
    func toStore(_ statement: StatementSpan, kind: StatementKind, prepared: NativePrepared?, limit: Int?, tick: @escaping () -> Bool,
                         giveUp: (() -> Bool)? = nil) -> RunOutcome.Status {
        let started = monotonicSeconds()
        var sql = statement.text
        var prefixBytes = 0
        var types = prepared?.storeTypes ?? []
        if let prepared, limit != nil || types.contains(where: { $0.castFirst != nil }) {
            // By position: names can be double. The line break keeps a trailing "-- comment" from swallowing what follows.
            // In a preview a text is cut at `previewTextBytes`: DuckDB makes a whole chunk of
            // values before it looks for an interrupt, and 2,048 values of 100 MB are not a preview.
            let list = types.indices.map { index -> String in
                let column = "#\(index + 1)"
                if let cast = types[index].castFirst { return "CAST(\(column) AS \(cast))" }
                if limit != nil, types[index].sql == "VARCHAR" {
                    return "CASE WHEN strlen(\(column)) > \(LocalSession.previewTextBytes) THEN left(\(column), \(LocalSession.previewTextBytes)) ELSE \(column) END"
                }
                return column
            }.joined(separator: ", ")
            let prefix = "SELECT \(list) FROM ("
            // A preview asks for one row more than it shows, to know whether there are more.
            sql = prefix + statement.text + "\n)" + (limit.map { " LIMIT \($0 + 1)" } ?? "")
            prefixBytes = prefix.utf8.count
            _ = prepared
        }
        // Measured with 2.0.1: with preserve_insertion_order off (a setting of the whole
        // instance, used for big loads) a result that is READ AS IT IS PRODUCED arrives out
        // of order even when the statement says ORDER BY (2,995,904 of 3,000,000 rows out of
        // place; a result that is collected first is in order). For the time of a query the
        // setting is on, and put back afterwards.
        // (Counted by the instance: two tabs may run at once, and the first to end must not put it back under the other.)
        let restoreOrder = prepared != nil && instance.holdInsertionOrder(on: worker.connection)
        defer { if restoreOrder { instance.releaseInsertionOrder(on: worker.connection) } }
        let table = instance.newStoreTable()
        var created = false
        var appender: NativeAppender?
        var names: [String] = prepared?.columnNames ?? []
        var rowCount = 0
        var complete = true
        // Asked to stop before it began, or while it was prepared (a pipe that was let go reads as an empty file, and
        // DuckDB prepares that without a word): not begun.
        if wasInterrupted { return .interrupted }
        do {
            let end = try worker.connection.stream(sql, tick: tick, header: { [self] header in
                guard header.returnType == DUCKDB_RESULT_TYPE_QUERY_RESULT, !header.names.isEmpty else { return }
                if prepared == nil { names = header.names; types = header.types }
                // What was cast in the user's instance arrives as that; the rest as it is.
                let definition = header.types.indices.map { "c\($0) " + (types.indices.contains($0) && types[$0].castFirst != nil ? types[$0].castFirst! : header.types[$0].sql) }
                _ = try store.execute("CREATE TABLE \(LocalInstance.storeTable(table)) (\(definition.joined(separator: ", ")))")
                created = true
                appender = try NativeAppender(store, catalog: LocalInstance.storeName, schema: "main", table: table)
            }, rows: { chunk, size in
                guard let appender else { return false }
                if let giveUp, giveUp() { throw NativeError(text: "INTERRUPT Error: Interrupted!") }
                if let limit {
                    // The one row too many that tells there is more is not kept.
                    if rowCount >= limit { complete = false; return false }
                    if rowCount + size > limit {
                        duckdb_data_chunk_set_size(chunk, idx_t(limit - rowCount))
                        try appender.append(chunk)
                        rowCount = limit
                        complete = false
                        return false
                    }
                }
                try appender.append(chunk)
                rowCount += size
                return true
            })
            try appender?.finish()
            appender = nil
            let executed = keepProfile(previewLimit: limit)
            guard created else {
                return end.returnType == DUCKDB_RESULT_TYPE_CHANGED_ROWS ? .rowsChanged(end.rowsChanged) : .done
            }
            let described = try store.execute("SELECT column_name, column_type FROM (DESCRIBE \(LocalInstance.storeTable(table)))")
            let storeColumns = (0..<described.rowCount).map { described.cell($0, 0) ?? "" }
            let columns = storeColumns.indices.map { index -> ResultColumn in
                let type = (types.indices.contains(index) ? types[index].display : nil) ?? described.cell(index, 1) ?? ""
                return ResultColumn(name: names.indices.contains(index) ? names[index] : storeColumns[index], typeName: type, typeClass: columnClass(ofTypeNamed: type))
            }
            let bytes = LocalInstance.storeTableBytes(store, table: table, rows: rowCount, columns: columns.count)
            // A query that was run (not a preview, and not inside a transaction, whose rows may
            // never come to exist) is kept when the store is persistent: from
            // the moment its row is written. Until then the table is nobody's and would be
            // dropped at the next opening of the store.
            if kind == .select, limit == nil, instance.keepsResults, !isInTransaction {
                let kept = KeptResult(id: UUID(), table: table, createdAt: Date(), statement: statement.text, elapsed: monotonicSeconds() - started, rowCount: rowCount,
                                      isComplete: complete, byteSize: bytes, columns: columns, storeColumns: storeColumns, clientInfo: nil, fingerprint: instance.sourceFingerprint)
                if (try? store.execute(ResultStoreSchema.insert(kept))) != nil {
                    return .result(StoreResult(instance: instance, data: instance.keptTable(table, byteSize: bytes), columns: columns, storeColumns: storeColumns,
                                               rowCount: rowCount, isComplete: complete, persistentID: kept.id, profile: executed))
                }
            }
            return .result(StoreResult(instance: instance, data: StoreTable(instance: instance, name: table, byteSize: bytes), columns: columns, storeColumns: storeColumns,
                                       rowCount: rowCount, isComplete: complete, profile: executed))
        } catch {
            appender = nil
            if created { instance.dropStoreTable(table) }
            guard let native = error as? NativeError else { return .failed(LocalSession.closedError) }
            if wasInterrupted || SQLErrorParser.isInterrupt(native.text) { return .interrupted }
            return .failed(sqlError(native.text, statement: statement, prefixBytes: prefixBytes))
        }
    }

    private static func columns(names: [String], fallbackNames: [String], typeNames: [String]?, typeIds: [duckdb_type]) -> [ResultColumn] {
        let count = typeNames?.count ?? fallbackNames.count
        let useNames = names.count == count ? names : fallbackNames
        return (0..<count).map { index in
            let type = typeNames?[index] ?? (index < typeIds.count ? typeName(typeIds[index]) : "")
            return ResultColumn(name: index < useNames.count ? useNames[index] : "", typeName: type, typeClass: columnClass(ofTypeNamed: type))
        }
    }

    /// Everything that is not a query: run as written.
    private func direct(_ statement: StatementSpan, kind: StatementKind, tick: @escaping () -> Bool) -> RunOutcome.Status {
        defer {
            // What may have changed the session's state (USE, SET, ATTACH, ...; a ROLLBACK takes some of it back).
            switch kind {
            case .attach, .detach, .set, .load, .prepare, .execute, .pragma, .call, .transaction, .multi, .other: noteState()
            default: break
            }
        }
        let status = toStore(statement, kind: kind, prepared: nil, limit: nil, tick: tick)
        switch status {
        case .failed, .interrupted:
            // After ROLLBACK or COMMIT failed or succeeded the transaction is over either way.
            if kind == .transaction, case .failed = status { noteTransaction(statement.text, failed: true) }
        default:
            if kind == .transaction { noteTransaction(statement.text) }
            if kind == .attach || kind == .detach { instance.refreshForeignDatabases(worker.connection) }
        }
        return status
    }

    /// Follows BEGIN / COMMIT / ROLLBACK, the only way to know whether a transaction is open
    /// (the C API does not say).
    private func noteTransaction(_ text: String, failed: Bool = false) {
        let syntax = instance.syntax
        guard let first = syntax.tokens(in: text).first(where: { $0.kind != .comment }) else { return }
        let word = (text as NSString).substring(with: NSRange(first.range)).uppercased()
        lock.lock(); defer { lock.unlock() }
        switch word {
        case "BEGIN", "START": if !failed { inTransaction = true }
        case "COMMIT", "END", "ROLLBACK", "ABORT": inTransaction = false      // a failed COMMIT rolls back
        default: break
        }
    }

    // MARK: preview

    func preview(_ sql: String, policy: PreviewPolicy) async -> PreviewOutcome {
        let outcome = await previewed(sql, policy: policy)
        if case .failed(let error) = outcome { return .failed(error.withLineContext(in: sql)) }
        return outcome
    }

    func preview(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome {
        let outcome = await previewed(statement, target: target, policy: policy)
        if case .failed(let error) = outcome { return .failed(error.withLineContext(in: statement)) }
        return outcome
    }

    private func previewed(_ sql: String, policy: PreviewPolicy) async -> PreviewOutcome {
        if let nul = LocalSession.nulError(in: sql) { return .failed(nul) }
        let syntax = instance.syntax
        if let refusal = policy.refusal(of: sql, syntax: syntax) { return .notPreviewable(refusal) }
        guard let statement = syntax.statements(in: sql).first else { return .notPreviewable(.empty) }
        return await preview(statement, as: sql, policy: policy, mapError: { $0 })
    }

    private func previewed(_ statement: String, target: PreviewTarget, policy: PreviewPolicy) async -> PreviewOutcome {
        if let nul = LocalSession.nulError(in: statement) { return .failed(nul) }
        let syntax = instance.syntax
        if target.kind == .statement { return await previewed(statement, policy: policy) }
        // The rules apply to the whole first: a part of a statement that is not a query is not previewed either.
        if let refusal = policy.refusal(of: statement, syntax: syntax) { return .notPreviewable(refusal) }
        guard let derived = syntax.previewSQL(for: target, in: statement) else { return .notPreviewable(.empty) }
        if let refusal = policy.refusal(of: derived.sql, syntax: syntax) { return .notPreviewable(refusal) }
        let length = (derived.sql as NSString).length
        let span = StatementSpan(index: 0, range: 0..<length, text: derived.sql)
        return await preview(span, as: statement, policy: policy) { [self] error in
            var error = error
            let mapped = error.range.flatMap { derived.originalRange(of: $0) }
            // A name that does not resolve in the part: either it is wrong in the whole
            // statement too (then that error, with its place, is the one to show), or it
            // belongs to the query around the part.
            if error.kind == .binding || error.kind == .catalog {
                do {
                    _ = try worker.connection.prepare(statement)
                    return SQLError(kind: .binding, type: "Binder", subtype: SQLError.dependsOnOuterQuery,
                                    message: "This part uses columns of the query around it and cannot be run on its own.", range: target.range)
                } catch let whole as NativeError {
                    let span = StatementSpan(index: 0, range: 0..<(statement as NSString).length, text: statement)
                    return sqlError(whole.text, statement: span)
                } catch {}
            }
            error.range = mapped ?? (error.range == nil ? nil : target.range)
            return error
        }
    }

    /// The attached database that is not DuckDB's own and that the statement would read: one
    /// it names before a dot, or the one the session is in. `nil` in the usual case that
    /// nothing of the kind is attached (then nothing is looked at).
    private func foreignDatabase(usedBy sql: String) -> String? {
        let foreign = instance.foreignDatabases
        guard !foreign.isEmpty else { return nil }
        if let current = (try? worker.connection.execute("SELECT lower(current_database())"))?.cells.first.flatMap({ $0 }), foreign.contains(current) { return current }
        let text = sql as NSString
        let tokens = instance.syntax.tokens(in: sql)
        for (index, token) in tokens.enumerated() where token.kind == .identifier || token.kind == .keyword {
            guard index + 1 < tokens.count, text.substring(with: NSRange(tokens[index + 1].range)).hasPrefix(".") else { continue }
            let lexeme = text.substring(with: NSRange(token.range))
            let name = lexeme.hasPrefix("\"") ? lexeme.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased() : lexeme.lowercased()
            if foreign.contains(name) { return name }
        }
        return nil
    }

    /// Runs `statement` as a preview. `mapError` (called on the session's queue) turns an error
    /// of the statement that was sent into the one the caller is given.
    private func preview(_ statement: StatementSpan, as sql: String, policy: PreviewPolicy, mapError: @escaping (SQLError) -> SQLError) async -> PreviewOutcome {
        if isInTransaction { return .notPreviewable(.openTransaction) }
        if instance.isRestoring { return .notPreviewable(.restoringAttachments) }
        // A preview that waited behind another statement starts its clock when it starts.
        return await enqueue(sql, ifCancelled: PreviewOutcome.interrupted) { [self] job in
            guard !isClosed else { return .failed(LocalSession.closedError) }
            if isInTransaction { return .notPreviewable(.openTransaction) }
            if let foreign = foreignDatabase(usedBy: statement.text) { return .notPreviewable(.foreignDatabase(foreign)) }
            let rules = previewRules()
            // (Not read: an interrupt came first, or the session is closing.)
            guard rules.isRead else { return wasInterrupted ? .interrupted : .failed(LocalSession.closedError) }
            if let refusal = rules.refusal(of: statement.text, policy: policy, syntax: instance.syntax) { return .notPreviewable(refusal) }
            let started = monotonicSeconds()
            // Remote files need the network's time; local data does not get it.
            let remote = !policy.remoteSources(in: statement.text, syntax: instance.syntax).isEmpty
            let budget = remote ? max(policy.timeBudget, policy.remoteTimeBudget) : policy.timeBudget
            // The budget is kept by a timer, not by this thread, which may be inside a long step when it runs out.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget) { [weak self] in self?.budgetSpent(job: job) }
            var overBudget: Bool { lock.withLock { overBudgetJob == job } }
            // Between steps the statement's own thread looks as well, and goes on asking for the
            // interrupt until it has ended: an interrupt that arrives while a statement is being
            // set up can be lost.
            let tick: () -> Bool = { [self] in
                if wasInterrupted { return false }
                if monotonicSeconds() - started > budget { lock.withLock { overBudgetJob = job }; return false }
                return !overBudget
            }
            // In a transaction that cannot write: whatever the statement reaches through a view
            // or a macro (a sequence, most of all), the database is as it was afterwards.
            // (Files are another matter, which is why only queries are previewed at all.)
            let guarded = beginGuard() == nil
            defer { if guarded || guardLeftOpen { endGuard() } }
            switch query(statement, limit: policy.rowLimit, tick: tick, giveUp: { [self] in overBudget || wasInterrupted || monotonicSeconds() - started > budget }) {
            case .result(let handle): return .result(handle)
            case .failed(let error):
                if error.message.contains("read-only mode") {
                    return .failed(SQLError(kind: .other, type: "Preview", message: "This query would change something in the database, so it is not run while typing. Run it to see its result."))
                }
                return overBudget ? .paused(elapsed: monotonicSeconds() - started) : .failed(mapError(error))
            case .interrupted: return overBudget && !wasInterrupted ? .paused(elapsed: monotonicSeconds() - started) : .interrupted
            case .rowsChanged, .done: return .notPreviewable(.notAQuery(.other("no rows")))
            }
        }
    }
}
