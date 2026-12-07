// Noticing that DuckDB installed or loaded an extension by itself. With automatic installs on
// (the default in the app's windows), a statement that needs a known core extension gets it as
// a side effect; the window then says so in a small notice.
//
// The engine reports it (`Instance.extensionChanges()`, with the statement that caused the
// change): `EngineExtensionWatcher` passes that on. `PollingExtensionWatcher` is the older
// way, for an engine without the event: it compares the installed and loaded extensions
// before and after statements (`Extensions.list`). The window knows only the protocol.
import DuckDBEngine
import Foundation

/// What changed among an instance's extensions without the person asking for it.
public struct ExtensionNotice: Equatable, Sendable {
    /// Newly installed (they were only "available" before), with where each came from.
    public var installed: [String]
    /// Newly loaded into the instance.
    public var loaded: [String]
    /// The source of each name when the engine says: "core", "community", a path.
    public var sources: [String: String]

    public init(installed: [String] = [], loaded: [String] = [], sources: [String: String] = [:]) {
        self.installed = installed
        self.loaded = loaded
        self.sources = sources
    }

    public var isEmpty: Bool { installed.isEmpty && loaded.isEmpty }

    /// Two changes that arrive close together are told as one.
    public func merged(with other: ExtensionNotice) -> ExtensionNotice {
        func union(_ a: [String], _ b: [String]) -> [String] { a + b.filter { !a.contains($0) } }
        return ExtensionNotice(installed: union(installed, other.installed), loaded: union(loaded, other.loaded),
                               sources: sources.merging(other.sources) { _, new in new })
    }

    /// "Installed and loaded extension httpfs (core)", "Loaded extensions icu, json", ...
    public var message: String {
        func names(_ list: [String]) -> String {
            let word = list.count == 1 ? "extension" : "extensions"
            return word + " " + list.map { name in sources[name].map { "\(name) (\($0))" } ?? name }.joined(separator: ", ")
        }
        let both = installed.filter(loaded.contains)
        let onlyInstalled = installed.filter { !loaded.contains($0) }
        let onlyLoaded = loaded.filter { !installed.contains($0) }
        var parts: [String] = []
        if !both.isEmpty { parts.append("Installed and loaded \(names(both))") }
        if !onlyInstalled.isEmpty { parts.append((parts.isEmpty ? "Installed " : "installed ") + names(onlyInstalled)) }
        if !onlyLoaded.isEmpty { parts.append((parts.isEmpty ? "Loaded " : "loaded ") + names(onlyLoaded)) }
        return parts.joined(separator: "; ")
    }
}

/// Whoever can tell that extensions changed by themselves. The window knows only this.
@MainActor
public protocol ExtensionChangeWatching: AnyObject {
    /// Called on the main actor with what is new.
    var onChange: ((ExtensionNotice) -> Void)? { get set }
    /// The instance to watch (`nil`: none, the database is closed).
    func attach(_ instance: Instance?)
    /// A statement has ended. `explicit`: it was run on purpose (⌘↩), not a live preview.
    func statementFinished(explicit: Bool)
    /// The person installed, loaded or updated something in the Extensions window: that is
    /// not news. What is there now becomes the starting point.
    func rebase()
}

/// The watcher that asks for the list. An explicit run is followed by one look; previews, of
/// which typing makes many, by at most one look every `previewInterval` seconds.
@MainActor
public final class PollingExtensionWatcher: ExtensionChangeWatching {
    public var onChange: ((ExtensionNotice) -> Void)?
    /// Seconds between two looks that previews cause.
    public var previewInterval: TimeInterval = 3
    /// Seconds an explicit run's look waits, so that the statements of one run make one look.
    public var settleDelay: TimeInterval = 0.05

    private var extensions: Extensions?
    private var known: [String: ExtensionInfo.State]?
    private var unavailable = false
    private var task: Task<Void, Never>?
    private var scheduled = false
    private var lastLook = -Double.infinity
    private var generation = 0
    private let clock: @Sendable () -> TimeInterval

    public init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public func attach(_ instance: Instance?) {
        attach(instance?.extensions)
    }

    public func attach(_ extensions: Extensions?) {
        generation += 1
        task?.cancel()
        task = nil
        scheduled = false
        self.extensions = extensions
        known = nil
        unavailable = false
        if extensions != nil { look(after: 0, report: false) }
    }

    public func statementFinished(explicit: Bool) {
        guard extensions != nil, !unavailable, !scheduled else { return }
        let wait = explicit ? settleDelay : max(settleDelay, lastLook + previewInterval - clock())
        look(after: wait, report: true)
    }

    public func rebase() {
        guard extensions != nil, !unavailable else { return }
        generation += 1
        task?.cancel()
        scheduled = false
        look(after: 0, report: false)
    }

    /// For tests: returns when the look that is scheduled or running has ended.
    public func settle() async {
        await task?.value
    }

    private func look(after delay: TimeInterval, report: Bool) {
        guard let extensions else { return }
        scheduled = true
        let generation = self.generation
        task = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.lastLook = self.clock()
            let list: [ExtensionInfo]
            do {
                list = try await extensions.list()
            } catch {
                guard self.generation == generation else { return }
                self.scheduled = false
                // An engine without the list (yet): nothing can be noticed, and asking again costs a throw each time.
                if case EngineError.unavailable = error { self.unavailable = true }
                return
            }
            guard self.generation == generation else { return }
            self.scheduled = false
            let now = Dictionary(list.map { ($0.name, $0.state) }, uniquingKeysWith: { first, _ in first })
            defer { self.known = now }
            guard report, let before = self.known else { return }
            let change = PollingExtensionWatcher.change(from: before, to: list)
            if !change.isEmpty { self.onChange?(change) }
        }
    }

    /// What is new in `list` compared with the states that were known.
    public static func change(from before: [String: ExtensionInfo.State], to list: [ExtensionInfo]) -> ExtensionNotice {
        var change = ExtensionNotice()
        for info in list {
            let old = before[info.name] ?? .available
            guard old != .builtIn, info.state != .builtIn, info.state != old else { continue }
            let wasInstalled = old == .installed || old == .loaded
            let isInstalled = info.state == .installed || info.state == .loaded
            if isInstalled, !wasInstalled { change.installed.append(info.name) }
            if info.state == .loaded, old != .loaded { change.loaded.append(info.name) }
            if let source = info.source, isInstalled { change.sources[info.name] = source }
        }
        return change
    }
}

/// The watcher on the engine's own event. A change that a statement caused is a notice; one
/// that came from the Extensions window (no statement) is not.
@MainActor
public final class EngineExtensionWatcher: ExtensionChangeWatching {
    public var onChange: ((ExtensionNotice) -> Void)?
    private var task: Task<Void, Never>?

    public init() {}

    public func attach(_ instance: Instance?) {
        task?.cancel()
        task = nil
        guard let instance else { return }
        let changes = instance.extensionChanges()
        task = Task { [weak self] in
            for await change in changes {
                guard !Task.isCancelled else { return }
                if let notice = EngineExtensionWatcher.notice(for: change) { self?.onChange?(notice) }
            }
        }
    }

    public func statementFinished(explicit: Bool) {}
    public func rebase() {}

    public static func notice(for change: ExtensionChange) -> ExtensionNotice? {
        guard change.statement != nil, !(change.installed.isEmpty && change.loaded.isEmpty) else { return nil }
        var sources: [String: String] = [:]
        for info in change.installed + change.loaded { if let source = info.source { sources[info.name] = source } }
        return ExtensionNotice(installed: change.installed.map(\.name), loaded: change.loaded.map(\.name), sources: sources)
    }
}
