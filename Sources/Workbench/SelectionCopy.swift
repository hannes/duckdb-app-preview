// Copying a selection of the grid: the cells are read from the result in pages and written as
// text off the main thread (a selection may be millions of cells), with progress, a way to
// stop, and a limit beyond which the answer is a sentence instead of a frozen window.
import DuckDBEngine
import Foundation

public enum CopyOutcome: Sendable, Equatable {
    case text(String)
    case cancelled
    /// More cells than one copy takes; nothing was read.
    case tooManyCells(Int)
    /// The text passed `ResultExport.textLimit` after this many rows.
    case tooMuchText(rows: Int)
    case failed(String)

    /// What to tell the user when nothing was copied; `nil` when there is nothing to say.
    public var message: (title: String, detail: String)? {
        let advice = "To get a whole result out, write it to a file: COPY (…) TO 'file.csv'."
        switch self {
        case .text, .cancelled: return nil
        case .tooManyCells(let cells):
            return ("The selection is too large to copy",
                    "\(Words.count(cells)) cells are selected; at most \(Words.count(ResultExport.cellLimit)) can be copied at once. " + advice)
        case .tooMuchText(let rows):
            return ("The selection is too large to copy",
                    "Its text passed \(Words.bytes(ResultExport.textLimit)) after \(Words.rows(rows)); nothing was copied. " + advice)
        case .failed(let why):
            return ("The selection could not be copied", why)
        }
    }
}

public extension ResultExport {
    /// The selection as text in a format. Reads pages of the result and writes them as it
    /// goes; checks for cancellation between pages. Call it off the main thread (it is the
    /// writing of the text that takes time, not only the reading). The SQL formats write
    /// nested values in SQL notation, from the typed values.
    /// - Parameter onProgress: rows done and rows in all, after every page, on the caller's thread.
    static func copy(_ selection: GridSelection, of handle: ResultHandle, as format: ExportFormat, includeHeader: Bool, pageSize: Int = 2_000,
                     cellLimit: Int = ResultExport.cellLimit, textLimit: Int = ResultExport.textLimit,
                     onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) async -> CopyOutcome {
        guard selection.cellCount <= cellLimit else { return .tooManyCells(selection.cellCount) }
        let rows = selection.rows, range = selection.columns
        guard range.upperBound < handle.columns.count else { return .failed("The result has changed.") }
        let columns = Array(handle.columns[range])
        var writer = Writer(format, columns: columns, includeHeader: includeHeader)
        // Typed values only where they change what is written.
        let sqlNotation = (format == .sqlInsert || format == .inList) && columns.contains { $0.nestedKind != nil }
        var offset = rows.lowerBound
        do {
            while offset <= rows.upperBound {
                try Task.checkCancellation()
                let page = try await handle.page(offset: offset, count: min(pageSize, rows.upperBound - offset + 1), structured: sqlNotation)
                guard page.rowCount > 0 else { break }
                // A page carries the beginning of a long text: what is copied is the whole one.
                var whole = WholeRows(page: page, handle: handle)
                for row in 0..<page.rowCount {
                    var literals: [String?]?
                    if sqlNotation {
                        var found: [String?] = []
                        for column in range {
                            guard let value = page.nested(row: row, column: column) else { found.append(nil); continue }
                            // A value that the page carries cut is asked for whole.
                            if value.isCut(at: .page) {
                                found.append(try await wholeSQLText(row: page.offset + row, column: column, of: handle))
                            } else {
                                found.append(value.sqlText)
                            }
                        }
                        literals = found
                    }
                    writer.append(try await whole.cells(row: row, columns: range), literals: literals)
                    if writer.byteCount > textLimit { return .tooMuchText(rows: offset + row + 1 - rows.lowerBound) }
                }
                offset += page.rowCount
                if writer.byteCount > textLimit { return .tooMuchText(rows: offset - rows.lowerBound) }
                onProgress?(offset - rows.lowerBound, rows.count)
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
        return .text(writer.finish())
    }
}

/// One copy at a time for a grid: started, watched and stopped from the main thread, done
/// somewhere else.
@MainActor
public final class SelectionCopy {
    public enum State: Equatable, Sendable {
        case idle
        case running(done: Int, total: Int)
    }

    public private(set) var state = State.idle { didSet { if state != oldValue { onChange?() } } }
    /// The state changed (progress, a start, an end).
    public var onChange: (() -> Void)?
    private var task: Task<Void, Never>?
    private var generation = 0

    public init() {}

    public var isRunning: Bool { state != .idle }

    /// "Copying 1,200,000 of 3,000,000 rows…"
    public var progressText: String {
        guard case .running(let done, let total) = state else { return "" }
        return done == 0 ? "Copying \(Words.rows(total))…" : "Copying \(Words.count(done)) of \(Words.rows(total))…"
    }
    public var fraction: Double {
        guard case .running(let done, let total) = state, total > 0 else { return 0 }
        return Double(done) / Double(total)
    }

    /// Starts a copy (and stops the one before it). `completion` is called on the main actor
    /// with the outcome, also for `.cancelled`; never for a copy that a newer one replaced.
    public func start(_ selection: GridSelection, of handle: ResultHandle, as format: ExportFormat, includeHeader: Bool,
                      cellLimit: Int = ResultExport.cellLimit, textLimit: Int = ResultExport.textLimit, pageSize: Int = 2_000,
                      completion: @escaping @MainActor (CopyOutcome) -> Void) {
        task?.cancel()
        generation += 1
        let mine = generation
        state = .running(done: 0, total: selection.rows.count)
        // (The task holds the model until it ends, which a cancelled copy does within a page.)
        task = Task.detached(priority: .userInitiated) { [self] in
            let outcome = await ResultExport.copy(selection, of: handle, as: format, includeHeader: includeHeader, pageSize: pageSize,
                                                  cellLimit: cellLimit, textLimit: textLimit) { done, total in
                Task { @MainActor in
                    guard self.generation == mine, self.state != .idle else { return }
                    self.state = .running(done: done, total: total)
                }
            }
            await MainActor.run {
                guard self.generation == mine else { return }
                self.task = nil
                self.state = .idle
                completion(outcome)
            }
        }
    }

    /// Stops the copy; its completion hears `.cancelled`.
    public func cancel() {
        task?.cancel()
    }
}
