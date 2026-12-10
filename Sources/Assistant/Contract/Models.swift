// The models a person can have on this Mac, and what the app may do with them: the first half
// of the Assistant contract (the second is Session.swift). Nothing here knows how a model is
// run: a runtime (llama.cpp or another) implements `ModelLibrary` and `Assistant`, the app
// and its tests work against the protocols, `AssistantMock` stands in until there is one.
import Foundation

/// The app's name, in one place: every sentence that says it reads it from here.
public enum AppName {
    public static let display = "DuckDB"
}

/// How much memory a Mac has, in the steps models are recommended for.
public enum MemoryTier: Int, Codable, Sendable, Comparable, CaseIterable {
    /// (48 GB is a step of its own: Macs are sold with it, and a model that needs well over
    /// half of 32 GB runs there with room to spare.)
    case gb8 = 8, gb16 = 16, gb32 = 32, gb48 = 48, gb64 = 64

    public static func < (a: MemoryTier, b: MemoryTier) -> Bool { a.rawValue < b.rawValue }

    /// The tier of a Mac with this much memory (a 24 GB Mac is of the 16 GB tier, a 36 GB
    /// Mac of the 32 GB tier; anything under 16 GB is of the lowest).
    public static func tier(forPhysicalMemory bytes: UInt64) -> MemoryTier {
        let gigabytes = Double(bytes) / Double(1 << 30)
        // (A Mac sold as "16 GB" reports a little less than 16 GiB on some configurations.)
        return allCases.last { Double($0.rawValue) <= gigabytes + 0.5 } ?? .gb8
    }

    public var title: String { "\(rawValue) GB" }
}

/// One model of the catalogue, or one the person imported.
public struct ModelEntry: Codable, Sendable, Equatable, Identifiable {
    /// Stable across versions of the catalogue: the chosen model is remembered by it.
    public var id: String
    public var name: String
    public var publisher: String
    /// The licence's name as its publisher writes it ("Apache 2.0"), and where it can be read.
    public var licence: String
    public var licenceURL: String?
    /// The bytes that are downloaded and kept on disk.
    public var downloadBytes: Int64
    /// The memory the model needs while it answers (weights, context, working memory).
    public var memoryBytes: Int64
    /// The smallest Mac it is recommended for.
    public var recommendedTier: MemoryTier
    /// How many tokens the model can keep in mind: the brief, the conversation, tool results.
    public var contextTokens: Int
    /// One sentence about what it is good at, for the list.
    public var summary: String
    /// The person brought the file (Import…): it is not in the catalogue and cannot be downloaded again.
    public var isImported: Bool
    /// Where the download comes from, as a person reads it ("huggingface.co/unsloth/…"); `nil`: not said.
    public var source: String?

    public init(id: String, name: String, publisher: String, licence: String, licenceURL: String? = nil, downloadBytes: Int64, memoryBytes: Int64,
                recommendedTier: MemoryTier, contextTokens: Int, summary: String = "", isImported: Bool = false, source: String? = nil) {
        self.id = id
        self.name = name
        self.publisher = publisher
        self.licence = licence
        self.licenceURL = licenceURL
        self.downloadBytes = downloadBytes
        self.memoryBytes = memoryBytes
        self.recommendedTier = recommendedTier
        self.contextTokens = contextTokens
        self.summary = summary
        self.isImported = isImported
        self.source = source
    }
}

/// Why a model is not usable.
public enum ModelFailure: Error, Sendable, Equatable {
    /// The download broke off; what arrived is kept and `download` goes on from there.
    case network(String)
    /// The file is not what the catalogue says (its checksum differs): it was removed.
    case verification
    case diskFull
    /// The disk has no room for the download, said before it begins: the bytes it needs
    /// (with a margin that stays free) and the bytes that are free.
    case noRoom(needed: Int64, available: Int64)
    /// Not a model file this runtime reads.
    case unreadable(String)
    case other(String)

    public var message: String {
        switch self {
        case .network(let text): return "The download stopped: \(text)"
        case .verification: return "The downloaded file was damaged and has been removed."
        case .diskFull: return "There is not enough room on the disk."
        case .noRoom(let needed, let available):
            return "There is not enough room on the disk: the download needs \(ByteText.size(needed)) free, and \(ByteText.size(available)) are."
        case .unreadable(let text): return "This file cannot be used as a model: \(text)"
        case .other(let text): return text
        }
    }
}

/// Where a model is between the catalogue and being usable.
public enum ModelState: Sendable, Equatable {
    case notDownloaded
    /// Bytes on disk of the bytes expected. `isPaused`: nothing is being transferred (the
    /// person paused it, or the app was quit); `download` resumes from `received`.
    case downloading(received: Int64, total: Int64, isPaused: Bool)
    /// The whole file is there and is being checked against the catalogue's checksum.
    case verifying
    case ready
    /// `received` is what is kept for a resume (0 when nothing is).
    case failed(ModelFailure, received: Int64)

    public var isReady: Bool { self == .ready }

    /// 0...1 while downloading, else `nil`.
    public var fraction: Double? {
        if case .downloading(let received, let total, _) = self, total > 0 { return min(1, Double(received) / Double(total)) }
        return nil
    }
}

/// The models on this Mac. Implemented by the runtime's side (files under Application
/// Support, a downloader that resumes); every function may be called from any thread.
public protocol ModelLibrary: AnyObject, Sendable {
    /// The memory of this Mac, in bytes (a test says something else).
    var physicalMemory: UInt64 { get }
    /// The catalogue and what was imported, in the order to list them.
    func entries() async -> [ModelEntry]
    func state(of id: String) async -> ModelState
    /// Every change of any model's state from now on. One stream per call; ends never.
    func changes() -> AsyncStream<ModelChange>
    /// Starts the download, or goes on with one that was paused or broke off. Returns at once;
    /// the states arrive through `changes()`: downloading, verifying, ready or failed.
    func download(_ id: String) async
    /// Stops transferring and keeps what arrived.
    func pause(_ id: String) async
    /// Removes the file (and a partial download). An imported model is gone from the list.
    func delete(_ id: String) async throws
    /// Takes a model file the person has (GGUF, for the llama.cpp runtime): checked, copied
    /// into the library, listed as ready. Throws `ModelFailure`.
    func importModel(at file: URL) async throws -> ModelEntry
}

public struct ModelChange: Sendable, Equatable {
    public var id: String
    public var state: ModelState
    /// The list itself changed (an import, an imported model deleted): read `entries()` again.
    public var listChanged: Bool
    public init(id: String, state: ModelState, listChanged: Bool = false) {
        self.id = id
        self.state = state
        self.listChanged = listChanged
    }
}

public enum ModelChoice {
    /// The smallest tier whose models write SQL well enough to be offered. Measured: the
    /// model of the 8 GB tier was too weak, so nothing is recommended below 16 GB, and a
    /// smaller Mac is told so plainly instead of being given a model that answers wrongly.
    public static let minimumTier = MemoryTier.gb16

    /// A model of the catalogue that is below what is recommended at all.
    public static func isBelowMinimum(_ entry: ModelEntry) -> Bool { !entry.isImported && entry.recommendedTier < minimumTier }

    /// The model to offer on a Mac with this much memory: the most capable one (the most
    /// memory needed) of at least `minimumTier` whose recommended tier the Mac reaches and
    /// that leaves a quarter of the memory to everything else; `nil` when none fits.
    public static func recommended(among entries: [ModelEntry], physicalMemory: UInt64) -> ModelEntry? {
        let tier = MemoryTier.tier(forPhysicalMemory: physicalMemory)
        return entries.filter { !$0.isImported && $0.recommendedTier >= minimumTier && $0.recommendedTier <= tier && fits($0, physicalMemory: physicalMemory) }
            .max { ($0.memoryBytes, $1.id) < ($1.memoryBytes, $0.id) }
    }

    /// Whether the model can run here at all: it needs no more than three quarters of the memory.
    public static func fits(_ entry: ModelEntry, physicalMemory: UInt64) -> Bool {
        UInt64(max(0, entry.memoryBytes)) <= physicalMemory / 4 * 3
    }

    /// A model of the catalogue that is for a larger Mac than the smallest one that is offered a model.
    public static func isLarger(_ entry: ModelEntry) -> Bool { !entry.isImported && entry.recommendedTier > minimumTier }

    /// The models to list on a Mac with this much memory. The larger models are listed only
    /// where they can run: a Mac they do not fit is shown the list it was always shown, not
    /// rows it can do nothing with. `isHere`: the model's file, or part of it, is on this
    /// Mac (then it is listed whatever its size, so that it can be removed).
    public static func listed(_ entries: [ModelEntry], physicalMemory: UInt64, isHere: (ModelEntry) -> Bool = { _ in false }) -> [ModelEntry] {
        entries.filter { !isLarger($0) || fits($0, physicalMemory: physicalMemory) || isHere($0) }
    }
}

public enum ByteText {
    /// "4.7 GB", "640 MB": as the Finder counts (1000).
    public static func size(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if value >= 1e9 { return String(format: value >= 1e11 ? "%.0f GB" : "%.1f GB", value / 1e9) }
        if value >= 1e6 { return String(format: "%.0f MB", value / 1e6) }
        // (Nothing yet, of a download: "0 MB of 5.7 GB".)
        return bytes <= 0 ? "0 MB" : String(format: "%.0f KB", max(1, value / 1e3))
    }
}
