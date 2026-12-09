// The models on this Mac, for the llama.cpp runtime: the catalogue (what was measured, with
// where each file is published and what it must hash to) and the GGUF files that are there.
//
// A model is READY when its file is in the models folder: the app's own
// (~/Library/Application Support/DuckDB/Models, where Import… puts a copy) or a folder
// that is only read (for development: `DUCKDB_APP_MODELS_DIR`, or a file named by
// `DUCKDB_APP_MODEL_PATH`; see LlamaRuntime.swift). Folders are looked through two levels
// deep; symbolic links are followed. A file whose name and size are a catalogue entry's is
// that entry; any other GGUF file is listed as imported.
//
// Weights are never part of the app or of the repository.
//
// `download` fetches a catalogue model's file from where the catalogue says, into
// `<file>.partial` in the app's folder, and gives it its name once its size and SHA-256 are
// the catalogue's (LlamaModelDownload.swift has how, and what goes over the network). A
// partial file that is there, from this launch or an earlier one, is a paused download:
// its length is how far it got, and no other note of a download is kept anywhere.
import Assistant
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
import Foundation

/// A model of the catalogue with where its file comes from.
public struct LlamaCatalogueModel: Sendable, Equatable {
    public var entry: ModelEntry
    /// The Hugging Face repository, the commit the file is taken at, and the file's name.
    public var repository: String
    public var commit: String
    public var file: String
    /// Of the file, as the repository's index states it (and as the downloaded bytes hashed).
    public var sha256: String

    /// Pinned: the commit is part of the address, so the bytes behind it never change.
    public var url: URL { URL(string: "https://huggingface.co/\(repository)/resolve/\(commit)/\(file)")! }
}

public enum LlamaCatalogue {
    /// What is offered, the largest first. Sizes, commits and hashes are the measurement
    /// experiment's manifest. Only models that were measured are here: the 9B is the smallest
    /// whose statements are right often enough (71% of 62 questions with the repair loop), and
    /// it is recommended from 16 GB up. The 4B is listed for what it is: below the minimum (45%).
    ///
    /// The two larger ones were measured beside the 9B on one Mac (M5 Pro, 48 GB), with the
    /// app's helper started as the app starts it, on the eight requests of one conversation
    /// about the sample data (a file question, a follow-up, a chart, a write):
    ///
    ///                file      in memory   context   loads in   first word   words a second
    ///     9B         5.7 GB    7.0 GB      16K       1.6 s      5.4 s        16 (44 tokens)
    ///     27B        16.7 GB   19.7 GB     16K       7.0 s      19.0 s       5 (15 tokens)
    ///     35B-A3B    22.0 GB   23.7 GB     32K       8.6 s      3.5 s        30 (67 tokens)
    ///
    /// "In memory" is the most the helper had resident with its context full: the file, which
    /// is mapped and has to stay in memory for the model to answer at speed, and what the
    /// helper allocates beside it (1.3, 2.9 and 1.7 GB). `memoryBytes` is that with a little
    /// room. "First word" is the first question after loading, when 5,500 tokens of
    /// instructions are read; a later question begins within 0.3 s (35B-A3B) to 1.6 s (27B).
    ///
    /// The 27B is a dense model: every word costs all of it, which makes it a third as fast
    /// as the 9B. Its context stays at 16K (a full 32K context takes it two minutes to read
    /// and another 1.1 GB). It is offered from 32 GB, where it takes 60% of the memory. The
    /// 35B-A3B is a mixture of experts that computes with a tenth of itself for each word:
    /// faster than the 9B, and 32K of context cost it 0.4 GB, so it has them. It is offered
    /// from 48 GB (47% of the memory); on 32 GB it is listed and can be chosen, not offered.
    /// Both called the tools in the form the prompts ask for, unchanged. Neither has been
    /// through the 62 questions: that a larger model is right more often is what is expected
    /// of it, not something measured here.
    public static let models: [LlamaCatalogueModel] = [
        LlamaCatalogueModel(
            entry: ModelEntry(id: "qwen3.5-35b-a3b", name: "Qwen3.5 35B-A3B", publisher: "Alibaba Cloud (GGUF by Unsloth)", licence: "Apache 2.0",
                              licenceURL: "https://www.apache.org/licenses/LICENSE-2.0", downloadBytes: 22_016_023_168,
                              // Measured: 23.7 GB with a full 32K context (23.3 GB at 16K).
                              memoryBytes: 24_000_000_000, recommendedTier: .gb48, contextTokens: 32_768,
                              summary: "The largest. It works with a part of itself at a time, so it answers as quickly as the 9B.",
                              source: "huggingface.co/unsloth/Qwen3.5-35B-A3B-GGUF"),
            repository: "unsloth/Qwen3.5-35B-A3B-GGUF", commit: "bc014a17be43adabd7066b7a86075ff935c6a4e2", file: "Qwen3.5-35B-A3B-Q4_K_M.gguf",
            sha256: "3b46d1066bc91cc2d613e3bc22ce691dd77e6f0d33c9060690d24ce6de494375"),
        LlamaCatalogueModel(
            entry: ModelEntry(id: "qwen3.5-27b", name: "Qwen3.5 27B", publisher: "Alibaba Cloud (GGUF by Unsloth)", licence: "Apache 2.0",
                              licenceURL: "https://www.apache.org/licenses/LICENSE-2.0", downloadBytes: 16_740_812_704,
                              // Measured: 19.7 GB with a full 16K context.
                              memoryBytes: 20_500_000_000, recommendedTier: .gb32, contextTokens: 16_384,
                              summary: "A larger model for a Mac with more memory. Slower: an answer takes about three times as long as the 9B’s.",
                              source: "huggingface.co/unsloth/Qwen3.5-27B-GGUF"),
            repository: "unsloth/Qwen3.5-27B-GGUF", commit: "3221f178a6b842d04f1fb42f1c413534adcc0a6a", file: "Qwen3.5-27B-Q4_K_M.gguf",
            sha256: "84b5f7f112156d63836a01a69dc3f11a6ba63b10a23b8ca7a7efaf52d5a2d806"),
        LlamaCatalogueModel(
            entry: ModelEntry(id: "qwen3.5-9b", name: "Qwen3.5 9B", publisher: "Alibaba Cloud (GGUF by Unsloth)", licence: "Apache 2.0",
                              licenceURL: "https://www.apache.org/licenses/LICENSE-2.0", downloadBytes: 5_680_522_464,
                              // Measured: 7.0 GB with a full 16K context; with room for the system's share.
                              memoryBytes: 7_500_000_000, recommendedTier: .gb16, contextTokens: 16_384,
                              summary: "The everyday choice: writes careful DuckDB SQL and answers in a few seconds.",
                              source: "huggingface.co/unsloth/Qwen3.5-9B-GGUF"),
            repository: "unsloth/Qwen3.5-9B-GGUF", commit: "3885219b6810b007914f3a7950a8d1b469d598a5", file: "Qwen3.5-9B-Q4_K_M.gguf",
            sha256: "03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8"),
        LlamaCatalogueModel(
            entry: ModelEntry(id: "qwen3.5-4b", name: "Qwen3.5 4B", publisher: "Alibaba Cloud (GGUF by Unsloth)", licence: "Apache 2.0",
                              licenceURL: "https://www.apache.org/licenses/LICENSE-2.0", downloadBytes: 2_740_937_888,
                              memoryBytes: 4_800_000_000, recommendedTier: .gb8, contextTokens: 16_384,
                              summary: "Small and quick, but it gets queries wrong too often to be recommended.",
                              source: "huggingface.co/unsloth/Qwen3.5-4B-GGUF"),
            repository: "unsloth/Qwen3.5-4B-GGUF", commit: "e87f176479d0855a907a41277aca2f8ee7a09523", file: "Qwen3.5-4B-Q4_K_M.gguf",
            sha256: "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4"),
    ]
}

/// A model that can be loaded: its file and what the helper is started with.
public struct LlamaModelFile: Sendable, Equatable {
    public var id: String
    public var name: String
    public var file: URL
    public var contextTokens: Int
}

/// What the assistant needs of the library.
public protocol LlamaModelFiles: Sendable {
    func modelFile(for id: String) -> LlamaModelFile?
}

public final class LlamaModelLibrary: ModelLibrary, LlamaModelFiles, @unchecked Sendable {
    /// The app's own folder: imports are copied here, and only files here are ever deleted.
    public let directory: URL
    /// Folders that are only looked into.
    public let readOnlyDirectories: [URL]
    /// Single files that are only used where they are.
    public let files: [URL]
    public let physicalMemory: UInt64
    public let catalogue: [LlamaCatalogueModel]
    /// The context an imported model is started with (its own limit is not read from the file).
    public static let importedContextTokens = 8_192

    private let lock = NSLock()
    private var found: [String: URL] = [:]
    private var imported: [ModelEntry] = []
    private var transient: [String: ModelState] = [:]
    private var listeners: [UUID: AsyncStream<ModelChange>.Continuation] = [:]
    /// The downloads under way, each with the task that runs it.
    private var transfers: [String: (download: LlamaModelDownload, task: Task<Void, Never>)] = [:]
    /// When listeners last heard of a download's progress (`DispatchTime`, in seconds).
    private var told: [String: Double] = [:]
    public let downloadSettings: LlamaDownloadSettings

    public init(directory: URL, readOnlyDirectories: [URL] = [], files: [URL] = [], physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                catalogue: [LlamaCatalogueModel] = LlamaCatalogue.models, downloadSettings: LlamaDownloadSettings = LlamaDownloadSettings()) {
        self.downloadSettings = downloadSettings
        self.directory = directory
        self.readOnlyDirectories = readOnlyDirectories
        self.files = files
        self.physicalMemory = physicalMemory
        self.catalogue = catalogue
        scan()
    }

    // MARK: what is there

    private static func size(of file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The GGUF files of a folder, two levels deep, without the projector files of vision models.
    private static func modelFiles(in directory: URL) -> [URL] {
        let manager = FileManager.default
        var out: [URL] = []
        func look(_ folder: URL, depth: Int) {
            guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names.sorted() where !name.hasPrefix(".") {
                let url = folder.appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                // (fileExists follows symbolic links: a link to a file or to a folder counts as what it points at.)
                guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if depth < 2 { look(url, depth: depth + 1) }
                } else if url.pathExtension.lowercased() == "gguf", !name.lowercased().contains("mmproj") {
                    out.append(url)
                }
            }
        }
        look(directory, depth: 1)
        return out
    }

    static func importedID(_ file: URL) -> String { "file-" + file.deletingPathExtension().lastPathComponent.lowercased() }

    /// Looks at the folders again.
    public func scan() {
        var found: [String: URL] = [:]
        var imported: [ModelEntry] = []
        let all = Self.modelFiles(in: directory) + readOnlyDirectories.flatMap(Self.modelFiles(in:)) + files.filter { FileManager.default.fileExists(atPath: $0.path) }
        for file in all {
            let size = Self.size(of: file)
            if let model = catalogue.first(where: { $0.file == file.lastPathComponent && $0.entry.downloadBytes == size }) {
                if found[model.entry.id] == nil { found[model.entry.id] = file }
                continue
            }
            let id = Self.importedID(file)
            guard found[id] == nil else { continue }
            found[id] = file
            imported.append(ModelEntry(id: id, name: file.deletingPathExtension().lastPathComponent, publisher: "Imported file", licence: "As its publisher states",
                                       downloadBytes: size, memoryBytes: size + size / 5 + 1_000_000_000, recommendedTier: .gb8,
                                       contextTokens: Self.importedContextTokens, isImported: true))
        }
        lock.withLock {
            self.found = found
            self.imported = imported
        }
    }

    public func modelFile(for id: String) -> LlamaModelFile? {
        let (file, entry): (URL?, ModelEntry?) = lock.withLock { (found[id], catalogue.first { $0.entry.id == id }?.entry ?? imported.first { $0.id == id }) }
        guard let file, let entry, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return LlamaModelFile(id: id, name: entry.name, file: file, contextTokens: entry.contextTokens)
    }

    /// Whether any model is ready (the app decides with it whether asking is offered).
    public var hasReadyModel: Bool { lock.withLock { !found.isEmpty } }

    // MARK: ModelLibrary

    public func entries() async -> [ModelEntry] {
        scan()
        let (here, imported) = lock.withLock { (Set(found.keys), self.imported) }
        // (A larger model than this Mac can run is listed only when its file, or part of it, is here.)
        let listed = ModelChoice.listed(catalogue.map(\.entry), physicalMemory: physicalMemory) { entry in
            here.contains(entry.id) || catalogue.contains { $0.entry.id == entry.id && LlamaModelDownload.size(of: LlamaModelDownload.partialFile(of: $0, in: directory)) > 0 }
        }
        return listed + imported
    }

    public func state(of id: String) async -> ModelState {
        let known: ModelState? = lock.withLock { transient[id] ?? (found[id] != nil ? .ready : nil) }
        if let known { return known }
        // A partial file is a download that waits to be taken up again, whichever launch began it.
        guard let model = catalogue.first(where: { $0.entry.id == id }) else { return .notDownloaded }
        let received = LlamaModelDownload.size(of: LlamaModelDownload.partialFile(of: model, in: directory))
        return received > 0 ? .downloading(received: min(received, model.entry.downloadBytes), total: model.entry.downloadBytes, isPaused: true) : .notDownloaded
    }

    public func changes() -> AsyncStream<ModelChange> {
        AsyncStream { continuation in
            let key = UUID()
            lock.withLock { listeners[key] = continuation }
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.listeners.removeValue(forKey: key) } }
        }
    }

    private func publish(_ id: String, _ state: ModelState, transient keep: Bool = false, listChanged: Bool = false) {
        let all: [AsyncStream<ModelChange>.Continuation] = lock.withLock {
            transient[id] = keep ? state : nil
            return Array(listeners.values)
        }
        for listener in all { listener.yield(ModelChange(id: id, state: state, listChanged: listChanged)) }
    }

    /// Progress of a download: `state(of:)` has it at once, listeners at the pace of `progressInterval`.
    private func progress(_ id: String, _ state: ModelState, now: Bool) {
        let all: [AsyncStream<ModelChange>.Continuation] = lock.withLock {
            // (A transfer that was taken out, by a pause or a removal, has nothing more to say.)
            guard transfers[id] != nil else { return [] }
            transient[id] = state
            let time = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            guard now || time - (told[id] ?? 0) >= downloadSettings.progressInterval else { return [] }
            told[id] = time
            return Array(listeners.values)
        }
        for listener in all { listener.yield(ModelChange(id: id, state: state)) }
    }

    /// Starts the download of a catalogue model, or goes on with the one whose partial file
    /// is there. Returns at once; nothing happens when the model is ready or on its way.
    public func download(_ id: String) async {
        guard let model = catalogue.first(where: { $0.entry.id == id }) else { return }
        scan()
        let download = LlamaModelDownload(model: model, directory: directory, settings: downloadSettings) { [weak self] state, now in
            self?.progress(id, state, now: now)
        }
        lock.withLock {
            guard found[id] == nil, transfers[id] == nil else { return }
            transient[id] = nil
            // (Under the lock: a pause that comes at once finds the transfer.)
            let task = Task.detached(priority: .utility) { [weak self] in
                let ending = await download.run()
                self?.ended(id, download, ending)
            }
            transfers[id] = (download, task)
        }
    }

    private func ended(_ id: String, _ download: LlamaModelDownload, _ ending: LlamaModelDownload.Ending) {
        // Taken out by a pause or a removal: they say what the state is.
        let mine: Bool = lock.withLock {
            guard transfers[id]?.download === download else { return false }
            transfers[id] = nil
            return true
        }
        guard mine else { return }
        switch ending {
        case .ready:
            scan()
            publish(id, .ready)
        case .failed(let failure, let received):
            publish(id, .failed(failure, received: received), transient: true)
        case .cancelled:
            // (Only a quit cancels without taking the transfer out.)
            lock.withLock { transient[id] = nil }
        }
    }

    /// Stops the transfer of this model, if there is one, and returns when its file is closed.
    private func stopTransfer(_ id: String) async -> Bool {
        let (transfer, underWay): ((download: LlamaModelDownload, task: Task<Void, Never>)?, Task<Void, Never>?) = lock.withLock {
            let transfer = transfers.removeValue(forKey: id)
            let underWay = stopping[id]
            if let transfer { stopping[id] = transfer.task }
            return (transfer, underWay)
        }
        guard let transfer else {
            // Somebody else is stopping it this moment (a pause, and a removal right behind it): its file is
            // closed when that is done, and not before.
            await underWay?.value
            return false
        }
        transfer.download.cancel()
        await transfer.task.value
        lock.withLock { if stopping[id] == transfer.task { stopping[id] = nil } }
        return true
    }
    /// The transfers that are being stopped: taken out of `transfers`, their files not yet closed.
    private var stopping: [String: Task<Void, Never>] = [:]

    /// Stops transferring; the partial file stays, and `download` goes on from its end.
    public func pause(_ id: String) async {
        guard await stopTransfer(id) else { return }
        lock.withLock { transient[id] = nil }
        // (Ready, when the pause came after the last byte and the check.)
        scan()
        publish(id, await state(of: id))
    }

    /// For tests: a transfer of this model is under way that nobody has begun to stop.
    func hasTransfer(_ id: String) -> Bool { lock.withLock { transfers[id] != nil } }

    /// For tests: the download of this model has ended one way or the other.
    func waitForDownload(_ id: String) async {
        let task = lock.withLock { transfers[id]?.task }
        await task?.value
    }

    /// Removes the model's file and what there is of a download of it (a download under
    /// way is stopped first). Only files in the app's own folder are ever removed.
    public func delete(_ id: String) async throws {
        _ = await stopTransfer(id)
        // (A transfer that was past its last look at a cancel has ended ready, and nobody looked since: its file is there.)
        scan()
        if let model = catalogue.first(where: { $0.entry.id == id }) {
            let partial = LlamaModelDownload.partialFile(of: model, in: directory)
            // This copy's own download has stopped: a lock that is still held is another copy's, which is writing the file.
            let descriptor = open(partial.path, O_WRONLY | O_CLOEXEC)
            if descriptor >= 0 {
                defer { close(descriptor) }
                guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                    throw ModelFailure.other("Another copy of \(AppName.display) is downloading this model.")
                }
                try? FileManager.default.removeItem(at: partial)
            } else {
                try? FileManager.default.removeItem(at: partial)
            }
        }
        let file = lock.withLock { found[id] }
        if let file {
            guard file.deletingLastPathComponent().standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path) else {
                throw ModelFailure.other("This model's file is not in \(AppName.display)’s own folder. Remove it in the Finder: \(file.path)")
            }
            do { try FileManager.default.removeItem(at: file) } catch { throw ModelFailure.other(error.localizedDescription) }
        }
        let wasImported = lock.withLock { imported.contains { $0.id == id } }
        scan()
        publish(id, .notDownloaded, listChanged: wasImported)
    }

    /// A GGUF file the person has: checked (it is a GGUF file; when its name and size are a
    /// catalogue entry's, its SHA-256 too), copied into the app's folder (a clone on APFS:
    /// the gigabytes are not on the disk twice), and ready.
    public func importModel(at file: URL) async throws -> ModelEntry {
        guard file.pathExtension.lowercased() == "gguf" else { throw ModelFailure.unreadable("it is not a GGUF file.") }
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw ModelFailure.unreadable("it cannot be read.") }
        let head = (try? handle.read(upToCount: 8)) ?? Data()
        try? handle.close()
        guard head.count == 8, head.prefix(4) == Data("GGUF".utf8) else { throw ModelFailure.unreadable("it is not a GGUF file.") }
        let version = head[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard (2...3).contains(version) else { throw ModelFailure.unreadable("its GGUF version (\(version)) is not one this version reads.") }
        let size = Self.size(of: file)
        let known = catalogue.first { $0.file == file.lastPathComponent && $0.entry.downloadBytes == size }
        let id = known?.entry.id ?? Self.importedID(file)
        if let known {
            // (A model that is installed and ready stays so while another file of its name is looked at, and when
            // that file turns out to be something else: nothing of the installed one was checked or removed.)
            let installed = lock.withLock { found[id] != nil }
            if !installed { publish(id, .verifying, transient: true) }
            let digest = await Task.detached(priority: .utility) { Self.sha256(of: file) }.value
            guard digest == known.sha256 else {
                if !installed { publish(id, .failed(.verification, received: 0), transient: true) }
                throw ModelFailure.unreadable("it is named like \(known.entry.name) but its contents are different (the checksum does not match).")
            }
        }
        let target = directory.appendingPathComponent(file.lastPathComponent)
        let partial = directory.appendingPathComponent("." + file.lastPathComponent + ".importing")
        if target.standardizedFileURL.resolvingSymlinksInPath() != file.standardizedFileURL.resolvingSymlinksInPath() {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // Copied under a name no model has (a hidden one, which the folder is never searched for), and given
                // its name when all of it is there: a copy that is cut short, by a full disk or by the app's end,
                // is never taken for a model, and the file that was installed before stays until the new one is whole.
                try? FileManager.default.removeItem(at: partial)
                try FileManager.default.copyItem(at: file, to: partial)
                guard rename(partial.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                try? FileManager.default.removeItem(at: partial)
                publish(id, FileManager.default.fileExists(atPath: target.path) ? .ready : .notDownloaded)
                if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { throw ModelFailure.diskFull }
                throw ModelFailure.other("The file could not be copied: \(error.localizedDescription)")
            }
        }
        scan()
        publish(id, .ready, listChanged: true)
        guard let entry = await entries().first(where: { $0.id == id }) else { throw ModelFailure.other("The file was copied but is not found.") }
        return entry
    }

    static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
