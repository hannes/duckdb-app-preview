// The model library without a network or a disk: three models of made-up sizes, downloads
// that take the time a test or a picture wants, pause and resume, a failure on demand.
// Deterministic: nothing here depends on the clock except the pace of a download.
import Foundation

public final class MockModelLibrary: ModelLibrary, @unchecked Sendable {
    /// The catalogue of the stand-in. The names are made up on purpose: which real models the
    /// app offers is decided when the runtime has been measured.
    public static let catalogue: [ModelEntry] = [
        ModelEntry(id: "abacus-4b", name: "Abacus 4B", publisher: "Example Labs", licence: "Apache 2.0", licenceURL: "https://www.apache.org/licenses/LICENSE-2.0",
                   downloadBytes: 2_600_000_000, memoryBytes: 4_200_000_000, recommendedTier: .gb8, contextTokens: 8_192,
                   summary: "Small and quick, but it gets queries wrong too often to be recommended."),
        ModelEntry(id: "slide-rule-12b", name: "Slide Rule 12B", publisher: "Example Labs", licence: "Apache 2.0", licenceURL: "https://www.apache.org/licenses/LICENSE-2.0",
                   downloadBytes: 7_400_000_000, memoryBytes: 10_500_000_000, recommendedTier: .gb16, contextTokens: 16_384,
                   summary: "The everyday choice: writes careful SQL and explains what it found."),
        ModelEntry(id: "difference-engine-32b", name: "Difference Engine 32B", publisher: "Open Weights Collective", licence: "MIT", licenceURL: "https://opensource.org/license/mit",
                   downloadBytes: 19_800_000_000, memoryBytes: 26_000_000_000, recommendedTier: .gb32, contextTokens: 32_768,
                   summary: "The most capable. Slower, and wants a Mac with plenty of memory."),
    ]

    public var physicalMemory: UInt64
    /// Bytes a second of a download; `nil` finishes it at once (tests).
    public var bytesPerSecond: Int64?
    /// The download of this model stops with a network failure when it reaches this many bytes, once.
    public var failAt: [String: Int64] = [:]
    /// A model that cannot be removed, and why.
    public var cannotDelete: [String: ModelFailure] = [:]
    /// The download of this model ends in a file that does not verify.
    public var corrupt: Set<String> = []
    /// How long "verifying" lasts.
    public var verifySeconds: Double = 0

    private let lock = NSLock()
    private var list: [ModelEntry]
    private var states: [String: ModelState] = [:]
    private var transfers: [String: Task<Void, Never>] = [:]
    private var listeners: [UUID: AsyncStream<ModelChange>.Continuation] = [:]

    public init(physicalMemory: UInt64 = 16 << 30, ready: Set<String> = [], bytesPerSecond: Int64? = nil, entries: [ModelEntry] = MockModelLibrary.catalogue) {
        self.physicalMemory = physicalMemory
        self.bytesPerSecond = bytesPerSecond
        list = entries
        for id in ready { states[id] = .ready }
    }

    public func entries() async -> [ModelEntry] { lock.withLock { list } }
    public func state(of id: String) async -> ModelState { lock.withLock { states[id] ?? .notDownloaded } }

    /// For pictures and tests: a model is in this state, without the steps before it.
    public func set(_ state: ModelState, for id: String) { publish(id, state) }

    public func changes() -> AsyncStream<ModelChange> {
        AsyncStream { continuation in
            let key = UUID()
            lock.withLock { listeners[key] = continuation }
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.listeners.removeValue(forKey: key) } }
        }
    }

    private func publish(_ id: String, _ state: ModelState, listChanged: Bool = false) {
        let all: [AsyncStream<ModelChange>.Continuation] = lock.withLock {
            states[id] = state
            return Array(listeners.values)
        }
        for listener in all { listener.yield(ModelChange(id: id, state: state, listChanged: listChanged)) }
    }

    public func download(_ id: String) async {
        let start: (total: Int64, received: Int64)? = lock.withLock {
            guard let entry = list.first(where: { $0.id == id }), !entry.isImported, transfers[id] == nil else { return nil }
            switch states[id] ?? .notDownloaded {
            case .ready, .verifying: return nil
            case .downloading(let received, _, _): return (entry.downloadBytes, received)
            case .failed(_, let received): return (entry.downloadBytes, received)
            case .notDownloaded: return (entry.downloadBytes, 0)
            }
        }
        guard let start else { return }
        publish(id, .downloading(received: start.received, total: start.total, isPaused: false))
        let task = Task { [weak self] in
            var received = start.received
            while received < start.total {
                guard let self, !Task.isCancelled else { return }
                if let pace = self.bytesPerSecond {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled else { return }
                    received = min(start.total, received + max(1, pace / 20))
                } else {
                    // At once, but still in two steps, so that a failure in the middle has a middle.
                    received = received < start.total / 2 ? start.total / 2 : start.total
                }
                let stop: Int64? = self.lock.withLock {
                    guard let at = self.failAt[id], received >= at else { return nil }
                    self.failAt[id] = nil
                    return at
                }
                if let stop {
                    self.lock.withLock { self.transfers[id] = nil }
                    self.publish(id, .failed(.network("The network connection was lost."), received: stop))
                    return
                }
                self.publish(id, .downloading(received: received, total: start.total, isPaused: false))
            }
            guard let self else { return }
            self.publish(id, .verifying)
            if self.verifySeconds > 0 { try? await Task.sleep(nanoseconds: UInt64(self.verifySeconds * 1e9)) }
            self.lock.withLock { self.transfers[id] = nil }
            let bad = self.lock.withLock { self.corrupt.remove(id) != nil }
            self.publish(id, bad ? .failed(.verification, received: 0) : .ready)
        }
        lock.withLock { transfers[id] = task }
    }

    /// For tests: the download of this model has ended one way or the other.
    public func waitForDownload(_ id: String) async {
        let task = lock.withLock { transfers[id] }
        await task?.value
    }

    public func pause(_ id: String) async {
        let task: Task<Void, Never>? = lock.withLock { transfers.removeValue(forKey: id) }
        task?.cancel()
        await task?.value
        if case .downloading(let received, let total, _) = await state(of: id) { publish(id, .downloading(received: received, total: total, isPaused: true)) }
    }

    public func delete(_ id: String) async throws {
        if let failure = lock.withLock({ cannotDelete[id] }) { throw failure }
        let task: Task<Void, Never>? = lock.withLock { transfers.removeValue(forKey: id) }
        task?.cancel()
        await task?.value
        let imported: Bool = lock.withLock {
            guard let index = list.firstIndex(where: { $0.id == id }), list[index].isImported else { return false }
            list.remove(at: index)
            return true
        }
        publish(id, .notDownloaded, listChanged: imported)
    }

    public func importModel(at file: URL) async throws -> ModelEntry {
        guard file.pathExtension.lowercased() == "gguf" else { throw ModelFailure.unreadable("it is not a GGUF file.") }
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let name = file.deletingPathExtension().lastPathComponent
        let entry = ModelEntry(id: "imported-" + name.lowercased(), name: name, publisher: "Imported file", licence: "As its publisher states",
                               downloadBytes: size, memoryBytes: size + size / 4, recommendedTier: .gb8, contextTokens: 8_192, isImported: true)
        lock.withLock { if !list.contains(where: { $0.id == entry.id }) { list.append(entry) } }
        publish(entry.id, .ready, listChanged: true)
        return entry
    }
}
