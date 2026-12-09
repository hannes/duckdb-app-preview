// The Extensions window's data: DuckDB's core extensions as the engine lists them, and the
// installs, loads and updates that are going on. Extensions installed from elsewhere are
// listed with their source; new ones are only offered from the core repository.
import DuckDBEngine
import Foundation

public struct ExtensionRow: Equatable, Sendable {
    public enum Activity: Equatable, Sendable { case none, installing, loading, updating }

    public var info: ExtensionInfo
    public var activity = Activity.none
    /// What the last action on this row ran into.
    public var error: String?
    /// What the last update said: "Updated to 951051f", "Up to date".
    public var note: String?

    public var stateText: String {
        switch activity {
        case .installing: return "Installing…"
        case .loading: return "Loading…"
        case .updating: return "Checking for an update…"
        case .none: break
        }
        switch info.state {
        case .builtIn: return "Built-in"
        case .loaded: return "Loaded"
        case .installed: return "Installed"
        case .available: return "Not installed"
        }
    }

    public var canInstall: Bool { activity == .none && info.state == .available }
    public var canLoad: Bool { activity == .none && info.state == .installed }
    public var canUpdate: Bool { activity == .none && (info.state == .installed || info.state == .loaded) }

    /// "core", "community", a path; "built-in" for what is part of the engine.
    public var sourceText: String {
        info.state == .builtIn ? "built-in" : (info.source ?? (info.state == .available ? "core" : ""))
    }
}

@MainActor
public final class ExtensionsModel {
    public enum Phase: Equatable, Sendable {
        case idle, loading, ready
        /// The engine has no extension manager (yet).
        case unavailable(String)
        case failed(String)
    }

    public private(set) var rows: [ExtensionRow] = []
    public private(set) var phase = Phase.idle
    /// Something is being installed, loaded or updated.
    public private(set) var isBusy = false
    /// The result of the last "Update All": "2 updated, 3 up to date".
    public private(set) var summary: String?
    public var filter = "" { didSet { if filter != oldValue { onChange?() } } }
    public var onChange: (() -> Void)?

    private var extensions: Extensions?
    private var task: Task<Void, Never>?

    public init() {}

    /// The rows the table shows: those whose name, alias or description contains the filter.
    public var visibleRows: [ExtensionRow] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.filter { row in
            row.info.name.lowercased().contains(needle) || row.info.description.lowercased().contains(needle)
                || row.info.aliases.contains { $0.lowercased().contains(needle) }
        }
    }

    /// The instance whose extensions are shown (`nil`: the window's database is closed).
    public func attach(_ extensions: Extensions?) {
        task?.cancel()
        self.extensions?.cancel()
        self.extensions = extensions
        rows = []
        summary = nil
        isBusy = false
        phase = .idle
        onChange?()
        if extensions != nil { reload() }
    }

    /// Whether these are the extensions the list is of. (An instance that was closed and opened again has others.)
    public func shows(_ extensions: Extensions?) -> Bool {
        extensions != nil && extensions === self.extensions
    }

    public func reload() {
        guard let extensions, !isBusy else { return }
        if rows.isEmpty { phase = .loading; onChange?() }
        task = Task { [weak self] in
            await self?.list(extensions)
        }
    }

    private func list(_ extensions: Extensions) async {
        do {
            let all = try await extensions.list()
            guard extensions === self.extensions else { return }
            let old = Dictionary(rows.map { ($0.info.name, $0) }, uniquingKeysWith: { first, _ in first })
            rows = all.map { info in
                var row = ExtensionRow(info: info)
                row.error = old[info.name]?.error
                row.note = old[info.name]?.note
                return row
            }
            phase = .ready
        } catch {
            guard extensions === self.extensions else { return }
            if case EngineError.unavailable = error {
                phase = .unavailable("The extension manager is not available yet.")
            } else if !(error is CancellationError) {
                phase = .failed(describe(error))
            }
        }
        onChange?()
    }

    private func describe(_ error: Error) -> String {
        if case EngineError.sql(let sql) = error { return sql.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? sql.message }
        return (error as? EngineError)?.description ?? error.localizedDescription
    }

    private func index(_ name: String) -> Int? {
        rows.firstIndex { $0.info.name == name || $0.info.aliases.contains(name) }
    }

    private func act(on name: String, _ activity: ExtensionRow.Activity, _ body: @escaping (Extensions) async throws -> String?) {
        guard let extensions, !isBusy else { return }
        if let index = index(name) {
            rows[index].activity = activity
            rows[index].error = nil
            rows[index].note = nil
        }
        isBusy = true
        summary = nil
        onChange?()
        task = Task { [weak self] in
            var note: String?
            var failure: String?
            do { note = try await body(extensions) } catch is CancellationError { note = "Cancelled" } catch { failure = self?.describe(error) }
            guard let self, extensions === self.extensions else { return }
            await self.list(extensions)
            if let index = self.index(name) {
                self.rows[index].activity = .none
                self.rows[index].error = failure
                self.rows[index].note = note
            } else if let failure {
                self.summary = failure
            }
            self.isBusy = false
            self.onChange?()
        }
    }

    /// Downloads from the core repository and loads, so that the statement that asked for the
    /// extension works when it is run again.
    public func install(_ name: String, thenLoad: Bool = true) {
        act(on: name, .installing) { extensions in
            try await extensions.install(name)
            if thenLoad { try await extensions.load(name) }
            return nil
        }
    }

    public func load(_ name: String) {
        act(on: name, .loading) { extensions in
            try await extensions.load(name)
            return nil
        }
    }

    public func update(_ name: String) {
        act(on: name, .updating) { extensions in
            ExtensionsModel.note(for: try await extensions.update(name))
        }
    }

    public func updateAll() {
        guard let extensions, !isBusy else { return }
        for index in rows.indices where rows[index].canUpdate {
            rows[index].activity = .updating
            rows[index].error = nil
        }
        isBusy = true
        summary = nil
        onChange?()
        task = Task { [weak self] in
            var updates: [ExtensionUpdate] = []
            var failure: String?
            do { updates = try await extensions.updateAll() } catch is CancellationError { failure = "Cancelled" } catch { failure = self?.describe(error) }
            guard let self, extensions === self.extensions else { return }
            await self.list(extensions)
            // (Where the list could not be read the rows are the old ones, still marked as being looked at.)
            for index in self.rows.indices where self.rows[index].activity == .updating { self.rows[index].activity = .none }
            for update in updates {
                if let index = self.index(update.name) { self.rows[index].note = ExtensionsModel.note(for: update) }
            }
            let updated = updates.filter(\.updated).count
            self.summary = failure ?? (updates.isEmpty ? "Nothing to update" : "\(updated) updated, \(updates.count - updated) up to date")
            self.isBusy = false
            self.onChange?()
        }
    }

    /// Stops what is being downloaded or loaded.
    public func cancel() {
        extensions?.cancel()
    }

    public func wait() async {
        await task?.value
    }

    static func note(for update: ExtensionUpdate) -> String {
        if update.updated {
            return "Updated" + (update.currentVersion.map { " to \($0)" } ?? "")
        }
        switch update.result {
        case "NO_UPDATE_AVAILABLE": return "Up to date"
        case "NOT_A_REPOSITORY": return "Not from a repository"
        case "NOT_INSTALLED": return "Not installed"
        default: return update.result.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
