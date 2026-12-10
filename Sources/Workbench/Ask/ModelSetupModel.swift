// Which model answers: the list of models with what each needs, the one that is recommended
// for this Mac, downloads, and the choice, which is kept in the app's preferences. No views.
// The app is fully usable as a SQL editor without any model; this only says what is offered.
import Assistant
import Foundation

/// What the app remembers about asking, in its preferences.
public final class AskSettings {
    public enum Key {
        public static let model = "AskModel"
        public static let offerDismissed = "AskModelOfferDismissed"
        public static let hidesQueryLog = "AskHideQueryLog"
    }
    /// Posted (object: nil) when a setting of asking that the windows show has changed.
    public static let didChange = Notification.Name("AskSettingsDidChange")

    /// The query log of a turn (every statement that was run, with what came back) is
    /// folded to one line. Off by default: the log is shown.
    public var hidesQueryLog: Bool {
        get { store.bool(forKey: Key.hidesQueryLog) }
        set {
            guard newValue != hidesQueryLog else { return }
            store.set(newValue, forKey: Key.hidesQueryLog)
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }
    private let store: UserDefaults
    public init(store: UserDefaults = .standard) { self.store = store }

    /// `ModelEntry.id` of the chosen model.
    public var chosenModel: String? {
        get { store.string(forKey: Key.model) }
        set { if let newValue { store.set(newValue, forKey: Key.model) } else { store.removeObject(forKey: Key.model) } }
    }

    /// The person said "Not Now" to the offer of a model: it is not made again by itself.
    public var offerDismissed: Bool {
        get { store.bool(forKey: Key.offerDismissed) }
        set { store.set(newValue, forKey: Key.offerDismissed) }
    }
}

@MainActor
public final class ModelSetupModel {
    public struct Row: Equatable, Sendable, Identifiable {
        public var entry: ModelEntry
        public var state: ModelState
        public var isRecommended: Bool
        /// It can run on this Mac at all.
        public var fits: Bool
        public var isChosen: Bool
        /// While it downloads: the seconds it will still take at the pace of the last while; `nil`: not known yet.
        public var secondsLeft: Double?
        public var id: String { entry.id }

        /// "Downloaded from huggingface.co/…, then checked against its published checksum."
        /// For a model that is not here yet and says where it comes from.
        public var origin: String? {
            guard let source = entry.source, !entry.isImported, !state.isReady else { return nil }
            return "Downloaded from \(source), then checked against its published checksum."
        }

        /// "7.4 GB download · needs 10.5 GB of memory": short enough to stand whole on one line behind the publisher.
        public var facts: String {
            (entry.isImported ? ByteText.size(entry.downloadBytes) + " on disk" : ByteText.size(entry.downloadBytes) + " download")
                + " · needs \(ByteText.size(entry.memoryBytes)) of memory"
        }

        /// "Licence: Apache 2.0. Downloaded from huggingface.co/…, then checked against its published checksum.":
        /// the licence, and where the file comes from while it is not here. On a line of its own that wraps: at the
        /// end of the line of sizes the licence was the part that was cut off.
        public var terms: String {
            // (An imported file's is a phrase, not a name: "as its publisher states".)
            let licence = entry.isImported ? entry.licence.prefix(1).lowercased() + entry.licence.dropFirst() : entry.licence
            return "Licence: \(licence)." + (origin.map { " " + $0 } ?? "")
        }

        /// It can be downloaded, or its download taken up again: only a model that can run here.
        public var canDownload: Bool { fits }

        /// What the row says about where the model is.
        public var status: String {
            // (Part of a download of a model that cannot run here, begun on another Mac's disk, say: it can only be given up.)
            if !fits, !state.isReady {
                let kept: Int64
                switch state {
                case .downloading(let received, _, _), .failed(_, let received): kept = received
                default: kept = 0
                }
                if kept > 0 { return "Needs more memory than this Mac has. \(ByteText.size(kept)) of its download are kept." }
            }
            switch state {
            case .notDownloaded: return !fits ? "Needs more memory than this Mac has" : (ModelChoice.isBelowMinimum(entry) ? "Below the recommended minimum: expect wrong answers" : "")
            case .downloading(let received, let total, let paused):
                return (paused ? "Paused at " : "") + "\(ByteText.size(received)) of \(ByteText.size(total))"
                    + (paused ? "" : " · " + (secondsLeft.map { DownloadPace.words(secondsLeft: $0) } ?? DownloadPace.estimating))
            case .verifying: return "Checking the download…"
            case .ready: return isChosen ? "In use" : "Ready"
            case .failed(let failure, let received): return failure.message + (received > 0 ? " \(ByteText.size(received)) are kept." : "")
            }
        }
    }

    public let library: ModelLibrary
    public let settings: AskSettings
    public private(set) var rows: [Row] = []
    public private(set) var isLoaded = false
    public var onChange: (() -> Void)?
    private var observers: [UUID: () -> Void] = [:]
    private var listening: Task<Void, Never>?
    /// How each download has been going, for the time it will still take.
    private var paces: [String: DownloadPace] = [:]
    /// The time, in seconds from any fixed moment (a test says its own).
    public var clock: () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// One more listener (every window has one; the list of models another). Keep the token to stop.
    public func observe(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }
    public func stopObserving(_ token: UUID) { observers[token] = nil }
    private func notify() {
        onChange?()
        for handler in observers.values { handler() }
    }

    public init(library: ModelLibrary, settings: AskSettings) {
        self.library = library
        self.settings = settings
    }

    deinit { listening?.cancel() }

    /// Reads the list and follows its changes from here on.
    public func start() {
        guard listening == nil else { return }
        let changes = library.changes()
        listening = Task { [weak self] in
            await self?.reload()
            for await change in changes {
                guard let self else { return }
                if change.listChanged { await self.reload() } else { self.apply(change) }
            }
        }
    }

    public func reload() async {
        let entries = await library.entries()
        var states: [String: ModelState] = [:]
        for entry in entries { states[entry.id] = await library.state(of: entry.id) }
        let recommended = ModelChoice.recommended(among: entries, physicalMemory: library.physicalMemory)?.id
        rows = entries.map { Row(entry: $0, state: states[$0.id] ?? .notDownloaded, isRecommended: $0.id == recommended,
                                 fits: ModelChoice.fits($0, physicalMemory: library.physicalMemory), isChosen: false,
                                 secondsLeft: secondsLeft($0.id, states[$0.id] ?? .notDownloaded)) }
        isLoaded = true
        reviewChoice()
        notify()
    }

    private func apply(_ change: ModelChange) {
        guard let index = rows.firstIndex(where: { $0.id == change.id }) else { return }
        rows[index].state = change.state
        rows[index].secondsLeft = secondsLeft(change.id, change.state)
        reviewChoice()
        notify()
    }

    /// Notes how far a download is now and says how long the rest takes; a download that
    /// is not transferring (paused, failed, done) forgets its pace.
    private func secondsLeft(_ id: String, _ state: ModelState) -> Double? {
        guard case .downloading(let received, let total, false) = state else {
            paces[id] = nil
            return nil
        }
        var pace = paces[id] ?? DownloadPace()
        pace.note(received: received, at: clock())
        paces[id] = pace
        return pace.secondsLeft(of: total)
    }

    /// The chosen model must be one that is ready: a model that has just become ready is
    /// taken when none is, and a choice that is gone falls to another ready one, or to none.
    private func reviewChoice() {
        let ready = rows.filter { $0.state.isReady && $0.fits }
        var chosen = settings.chosenModel
        if chosen.map({ id in !ready.contains { $0.id == id } }) ?? true {
            chosen = (ready.first(where: \.isRecommended) ?? ready.first { !ModelChoice.isBelowMinimum($0.entry) } ?? ready.first)?.id
            // (Before the list is read the stored choice is left alone.)
            if isLoaded, chosen != settings.chosenModel { settings.chosenModel = chosen }
        }
        for index in rows.indices { rows[index].isChosen = rows[index].id == chosen }
    }

    /// The model that answers: chosen and ready. `nil`: there is none, and the window is the SQL editor.
    public var activeModel: ModelEntry? { rows.first { $0.isChosen && $0.state.isReady }?.entry }
    public var recommended: Row? { rows.first(where: \.isRecommended) }
    /// A download that is under way (the first, for a line of progress).
    public var downloading: Row? { rows.first { if case .downloading(_, _, false) = $0.state { return true } else { return $0.state == .verifying } } }

    /// What the quiet offer says when no model is ready: the recommended model, with its
    /// size and licence. `nil`: nothing to offer (one is ready, or the person said not now).
    public var offer: Row? {
        guard isLoaded, activeModel == nil, !settings.offerDismissed else { return nil }
        return recommended
    }

    /// On a Mac below the minimum: said plainly, instead of an offer.
    public var smallMacNote: String? {
        guard isLoaded, recommended == nil else { return nil }
        return String(memoryLine.dropLast()) + ". The models that answer reliably need \(ModelChoice.minimumTier.title) or more, so none is offered here. The SQL editor and the terminal work as always."
    }

    public func dismissOffer() {
        settings.offerDismissed = true
        notify()
    }

    /// (Not a model that cannot run here: what there is of its download can be given up, not gone on with.)
    public func download(_ id: String) {
        guard rows.first(where: { $0.id == id })?.canDownload != false else { return }
        Task { await library.download(id) }
    }
    public func pause(_ id: String) { Task { await library.pause(id) } }

    /// Why the last removal could not be done, in words; `nil` after the next one that could.
    public private(set) var problem: String?

    public func delete(_ id: String) async {
        do {
            try await library.delete(id)
            if problem != nil { problem = nil; notify() }
        } catch {
            problem = (error as? ModelFailure)?.message ?? error.localizedDescription
            notify()
            return
        }
        // (An imported file is gone from the list with its file, and so is a model that is listed only for what was here of it.)
        if !rows.contains(where: { $0.id == id && ($0.entry.isImported || !$0.fits) }) { return }
        await reload()
    }

    public func choose(_ id: String) {
        guard rows.contains(where: { $0.id == id && $0.state.isReady && $0.fits }) else { return }
        settings.chosenModel = id
        reviewChoice()
        notify()
    }

    /// Import…: `nil` when it worked, else what to say.
    public func importModel(at file: URL) async -> String? {
        do {
            let entry = try await library.importModel(at: file)
            await reload()
            if activeModel == nil { choose(entry.id) }
            return nil
        } catch {
            return (error as? ModelFailure)?.message ?? error.localizedDescription
        }
    }

    /// "This Mac has 16 GB of memory."
    public var memoryLine: String {
        "This Mac has \(Int((Double(library.physicalMemory) / Double(1 << 30)).rounded())) GB of memory."
    }
}

/// The pace of a download over the last while, and what is left of it in words.
public struct DownloadPace: Sendable {
    /// The pace is taken over this many seconds: long enough that a burst or a stall of a
    /// second does not make the estimate jump, short enough to follow a connection that changed.
    public static let window = 20.0
    /// Nothing is said before this many seconds were seen: the first moments of a transfer say little.
    public static let least = 3.0
    private var samples: [(at: Double, received: Int64)] = []

    public init() {}

    public mutating func note(received: Int64, at time: Double) {
        // (Fewer bytes than before: the download started over.)
        if let last = samples.last, received < last.received { samples = [] }
        samples.append((time, received))
        while samples.count > 2, time - samples[1].at >= Self.window { samples.removeFirst() }
    }

    public func secondsLeft(of total: Int64) -> Double? {
        guard let first = samples.first, let last = samples.last, last.at - first.at >= Self.least, last.received > first.received else { return nil }
        let pace = Double(last.received - first.received) / (last.at - first.at)
        return Double(max(0, total - last.received)) / pace
    }

    /// What stands in the place of the time while there is no pace yet (the first seconds, and after a resume).
    public static let estimating = "estimating the time left…"

    /// "about 4 minutes left", "about 1 hour 20 minutes left", "less than a minute left".
    public static func words(secondsLeft: Double) -> String {
        guard secondsLeft >= 60 else { return "less than a minute left" }
        let minutes = Int((secondsLeft / 60).rounded())
        if minutes < 60 { return "about \(minutes) minute\(minutes == 1 ? "" : "s") left" }
        // (Hours are said to five minutes: more would pretend to know.)
        let rounded = (minutes + 2) / 5 * 5
        let (hours, rest) = (rounded / 60, rounded % 60)
        return "about \(hours) hour\(hours == 1 ? "" : "s")" + (rest > 0 ? " \(rest) minutes" : "") + " left"
    }
}
