// The download of one model file: from the catalogue's address into `<file>.partial` in the
// app's models folder, checked against the catalogue's size and SHA-256, and only then
// renamed to its name. `LlamaModelLibrary.download` starts one; this file is all of the
// app's use of the network for models.
//
// What goes over the network: one GET for the catalogue's address (https, a pinned commit
// of a Hugging Face repository) and the redirect it answers with (to its storage), when the
// person presses Download, and again when a download is resumed. Nothing else: no
// telemetry, no account, no token. The session is ephemeral and keeps no cookies, no cache
// and no credentials; the request says "DuckDB.app/<version>" and nothing about the Mac or
// the person.
//
// The partial file is the whole state of a download. Bytes are only ever appended to it,
// so whatever is in it is the beginning of the file, whenever the app stops: a pause, a
// broken connection, a quit, a crash. Its length is where the next request begins
// (`Range: bytes=<length>-`); nothing else is written down anywhere. The hash is kept
// while the bytes arrive; what was on disk before is hashed again first (about a second a
// gigabyte), so the file is never read whole into memory and never trusted unread. Should
// the bytes on disk be wrong all the same (a power cut can leave a file longer than what
// was written), the hash says so at the end, the file is removed, and the next download
// starts from nothing.
//
// A server that does not do ranges answers 200 with the whole file: the partial is emptied
// and the download starts over. 416 (the range begins past the server's file): the same,
// once. A file of another length than the catalogue's is refused as soon as the server
// says its length, not after gigabytes.
//
// Backups: the partial and the downloaded file are excluded from Time Machine. They can be
// had again with one click, a backup of gigabytes of weights helps nobody, and an hourly backup
// during a download would copy the growing partial again and again. A file the person
// imported is not excluded: it may be the only copy.
//
// Not on a Mac (Linux) the same code runs: URLSession is in FoundationNetworking, SHA-256 is
// our own (Sources/SHA256Fallback), and three things of the Mac's have no counterpart there
// and are left out: the room the system can clear for the person, keeping the machine awake,
// and the exclusion from backups.
import Assistant
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What downloads are made with. The app uses the defaults; a test says where its server
/// is, how much room the disk has, and does not wait between tries.
public struct LlamaDownloadSettings: Sendable {
    /// Where a model's file is fetched from: the catalogue's pinned address.
    public var address: @Sendable (LlamaCatalogueModel) -> URL = { $0.url }
    /// The bytes that are free for a download in the volume of this folder; `nil`: not known (the download is tried).
    public var freeSpace: @Sendable (URL) -> Int64? = { LlamaDownloadSettings.freeSpace(in: $0) }
    /// Room that must be left when the file is whole: a Mac with a full disk is a worse problem than no model.
    public var margin: Int64 = 1_000_000_000
    public var userAgent = LlamaDownloadSettings.userAgent
    /// Listeners hear of progress this often, in seconds (`state(of:)` is always current).
    public var progressInterval = 0.25
    /// A connection that broke is taken up again by itself this many times in a row, after
    /// `retryDelay` seconds (doubled each time). Then the download is `.failed(.network)`
    /// and waits for the person. A try that brought bytes starts the count again.
    public var retries = 3
    public var retryDelay = 2.0
    /// Seconds without a byte after which a connection counts as broken.
    public var idleTimeout = 60.0

    public init() {}

    public static func freeSpace(in folder: URL) -> Int64? {
        #if !canImport(Darwin)
        return ((try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? NSNumber)?.int64Value
        #else
        // (An address keeps what it was told of its volume: asked through the same one, the figure would be the first one for good.)
        var folder = folder
        folder.removeAllCachedResourceValues()
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // (What the Finder shows as available: with what the system can clear for something the person asked for.)
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
        #endif
    }

    /// "DuckDB.app/0.1.0": the app and its own version (not the version of the DuckDB inside,
    /// whose own requests say "duckdb/<its version>").
    public static var userAgent: String {
        AppName.display + ".app/" + ((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0")
    }
}

/// The downloads of this process that are under way, so that leaving the process can stop
/// them all without knowing who started them.
public enum LlamaDownloads {
    private static let lock = NSLock()
    private static var running: [ObjectIdentifier: LlamaModelDownload] = [:]

    static func add(_ download: LlamaModelDownload) { lock.withLock { running[ObjectIdentifier(download)] = download } }
    static func remove(_ download: LlamaModelDownload) { lock.withLock { _ = running.removeValue(forKey: ObjectIdentifier(download)) } }

    /// The app is quitting: every transfer is cancelled, and nothing is waited for. What
    /// arrived is in the partial files and the next launch goes on from there. (Without
    /// this call the process would end the same way, with the connections cut by the
    /// system; this only makes the order plain.)
    public static func cancelAllForExit() { cancelAll(in: nil) }

    /// The same for the downloads into one folder only (the tests, which run beside each other
    /// in one process, each with a folder of its own); `nil`: all of them.
    static func cancelAll(in folder: URL?) {
        let all = lock.withLock { running.values.filter { folder == nil || $0.isInto(folder!) } }
        for download in all { download.cancel() }
    }

    public static var count: Int { lock.withLock { running.count } }
    static func count(in folder: URL) -> Int { lock.withLock { running.values.filter { $0.isInto(folder) }.count } }
}

/// One download from its start (or its resumption) to its end.
final class LlamaModelDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Ending: Equatable {
        /// Verified and under its name.
        case ready
        /// Stopped by `cancel` (a pause, a removal, a quit); the partial is as far as it got.
        case cancelled
        case failed(ModelFailure, received: Int64)
    }

    /// How one request ended.
    private enum Attempt {
        case whole
        case cancelled
        /// The connection broke or was refused; the partial is kept.
        case broken(String)
        /// 416: the server has no such range.
        case noSuchRange
        /// The server's file is not as long as the catalogue's.
        case otherFile
        case disk(ModelFailure)
        /// The partial is no longer where it was opened.
        case removed
    }

    let model: LlamaCatalogueModel
    let partial: URL
    let target: URL
    private let settings: LlamaDownloadSettings
    private let total: Int64
    /// Called with every state on the way; `true`: listeners hear of it now (not at the pace of progress).
    private let report: @Sendable (ModelState, Bool) -> Void

    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionTask?
    private var waiting: CheckedContinuation<Attempt, Never>?
    // Touched only by the run and, during a request, by the session's (serial) delegate queue.
    private var descriptor: Int32 = -1
    private var hasher = SHA256()
    private var received: Int64 = 0
    /// What the server called the version of the file that the partial is the beginning of, if it said.
    private var validator: String?
    private var verdict: Attempt?
    private var asked: URL?
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "model download"
        return queue
    }()

    func isInto(_ folder: URL) -> Bool { partial.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }

    init(model: LlamaCatalogueModel, directory: URL, settings: LlamaDownloadSettings, report: @escaping @Sendable (ModelState, Bool) -> Void) {
        self.model = model
        self.settings = settings
        self.report = report
        total = model.entry.downloadBytes
        target = directory.appendingPathComponent(model.file)
        partial = Self.partialFile(of: model, in: directory)
    }

    static func partialFile(of model: LlamaCatalogueModel, in directory: URL) -> URL { directory.appendingPathComponent(model.file + ".partial") }

    /// Stops the transfer where it is. Does not wait; `run` returns `.cancelled` soon after.
    func cancel() {
        let task: URLSessionTask? = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    // MARK: the run

    func run() async -> Ending {
        LlamaDownloads.add(self)
        // The Mac does not fall asleep in the middle of gigabytes, and the app is not napped; a quit is not held up by this.
        #if canImport(Darwin)
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Downloading \(model.entry.name)")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        #endif
        let ending = await transfer()
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
        LlamaDownloads.remove(self)
        return ending
    }

    private func transfer() async -> Ending {
        let directory = partial.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) } catch {
            return .failed(.other("The folder for models could not be made: \(error.localizedDescription)"), received: 0)
        }
        // Appending only: whatever is in the file is the beginning of the model's file.
        descriptor = open(partial.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return .failed(.other("The download's file could not be opened: \(String(cString: strerror(errno)))"), received: 0) }
        // One writer: a second copy of the app that downloads the same model would append its bytes among these.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            return .failed(.other("Another copy of \(AppName.display) is downloading this model."), received: Self.size(of: partial))
        }
        Self.excludeFromBackup(partial)
        var existing = Self.size(of: partial)
        if existing > total {
            // Longer than the file can be: not its beginning.
            guard ftruncate(descriptor, 0) == 0 else { return .failed(.other("The download's file could not be emptied."), received: 0) }
            existing = 0
        }
        if let free = settings.freeSpace(directory), free < total - existing + settings.margin {
            if existing == 0 { unlink(partial.path) }
            return .failed(.noRoom(needed: total - existing + settings.margin, available: max(0, free)), received: existing)
        }
        validator = existing > 0 ? Self.validator(of: descriptor) : nil
        report(.downloading(received: existing, total: total, isPaused: false), true)
        guard rehash(existing) else {
            return isCancelled ? .cancelled : .failed(.other("What was downloaded before could not be read."), received: existing)
        }

        var failures = 0
        var startedOver = false
        while received < total {
            if isCancelled { return .cancelled }
            let before = received
            switch await request() {
            case .whole: break
            case .cancelled: return .cancelled
            case .disk(let failure): return .failed(failure, received: received)
            case .removed: return removed()
            case .otherFile:
                // Not the file the catalogue names: nothing of it is of use.
                discard()
                return .failed(.verification, received: 0)
            case .noSuchRange:
                guard !startedOver, startOver() else { return .failed(.network("the server does not have the part of the file that was asked for."), received: received) }
                startedOver = true
            case .broken(let text):
                failures = received > before ? 1 : failures + 1
                guard failures <= settings.retries else { return .failed(.network(text), received: received) }
                // (In short steps: a pause or a removal that comes meanwhile is not kept waiting for the next try.)
                let until = Date().addingTimeInterval(settings.retryDelay * Double(1 << (failures - 1)))
                while !isCancelled, Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
        }
        if isCancelled { return .cancelled }

        // (Looked at once more: the last bytes may have gone into a file that is in the Trash by now.)
        guard isInPlace else { return removed() }
        report(.verifying, true)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard Self.size(of: partial) == total, digest == model.sha256.lowercased() else {
            discard()
            return .failed(.verification, received: 0)
        }
        // On disk before it has its name; then the name, in one step: a file called like a model is a whole, checked model.
        Self.setValidator(nil, of: descriptor)
        fsync(descriptor)
        guard rename(partial.path, target.path) == 0 else {
            return .failed(.other("The downloaded file could not be put in place: \(String(cString: strerror(errno)))"), received: total)
        }
        Self.excludeFromBackup(target)
        return .ready
    }

    /// The bytes that are on disk already go through the hash, as if they had just arrived.
    private func rehash(_ existing: Int64) -> Bool {
        hasher = SHA256()
        received = 0
        guard existing > 0 else { return true }
        guard let handle = try? FileHandle(forReadingFrom: partial) else { return false }
        defer { try? handle.close() }
        while received < existing {
            if isCancelled { return false }
            let wanted = Int(min(Int64(4 << 20), existing - received))
            guard let chunk = try? handle.read(upToCount: wanted), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            received += Int64(chunk.count)
        }
        return true
    }

    /// The partial is emptied and the hash begins again: the next bytes are the file's first.
    private func startOver() -> Bool {
        guard ftruncate(descriptor, 0) == 0 else { return false }
        hasher = SHA256()
        received = 0
        validator = nil
        Self.setValidator(nil, of: descriptor)
        return true
    }

    /// The file that is written to is still the one at the partial's place: not removed and not moved away
    /// (to the Trash, say) since it was opened. Bytes that go to a file that is elsewhere are a download nobody gets.
    private var isInPlace: Bool {
        var mine = stat()
        var there = stat()
        guard descriptor >= 0, fstat(descriptor, &mine) == 0 else { return true }
        guard stat(partial.path, &there) == 0 else { return errno != ENOENT }
        return mine.st_dev == there.st_dev && mine.st_ino == there.st_ino
    }

    /// What is at the partial's place now, if anything, is not this download's: it is left alone.
    private func removed() -> Ending {
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
        return .failed(.other("The download's file was removed while it was being written. Start the download again."), received: 0)
    }

    private func discard() {
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
        unlink(partial.path)
    }

    // MARK: one request

    private func request() async -> Attempt {
        let address = settings.address(model)
        var request = URLRequest(url: address)
        request.httpMethod = "GET"
        if received > 0 {
            request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range")
            // The rest of that version only: a server whose file is another one by now answers with the whole of it,
            // and not with an end that does not belong to this beginning.
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = settings.idleTimeout
        // (Bytes as they are in the file: a range of a compressed answer would be a range of something else.)
        configuration.httpAdditionalHeaders = ["User-Agent": settings.userAgent, "Accept": "*/*", "Accept-Encoding": "identity"]
        verdict = nil
        asked = address
        return await withCheckedContinuation { continuation in
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            let task = session.dataTask(with: request)
            let stop: Bool = lock.withLock {
                waiting = continuation
                self.task = task
                return cancelled
            }
            task.resume()
            // (A cancel that came just before this request began.)
            if stop { task.cancel() }
            // The session lets go of this object when its one task is done.
            session.finishTasksAndInvalidate()
        }
    }

    private func stop(_ task: URLSessionTask, _ why: Attempt) {
        if verdict == nil { verdict = why }
        task.cancel()
    }

    /// Hugging Face answers the pinned address with a redirect to where the bytes are. It is
    /// followed with the same range, and never from https to anything else.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let to = request.url, let scheme = to.scheme?.lowercased(), scheme == "https" || asked?.scheme?.lowercased() == scheme else {
            verdict = .broken("the server pointed to an address that is not secure.")
            completionHandler(nil)
            return
        }
        var next = request
        if received > 0 {
            next.setValue("bytes=\(received)-", forHTTPHeaderField: "Range")
            if let validator { next.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 206:
            // "bytes 1000-2999/3000": it must begin where the partial ends, and be of the catalogue's file.
            let range = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range") ?? "").lowercased()
            let numbers = range.split(whereSeparator: { !$0.isNumber }).compactMap { Int64($0) }
            if numbers.first != received {
                stop(dataTask, .broken("the server sent another part of the file than was asked for."))
            } else if numbers.count == 3, numbers[2] != total {
                stop(dataTask, received > 0 ? .broken(Self.notTheFile) : .otherFile)
            }
        case 200:
            if response.expectedContentLength >= 0, response.expectedContentLength != total {
                // Not the catalogue's file. With a part of it here already, this answer is the odd one
                // (a page from whatever stands between here and the server): the part is not given up for it.
                stop(dataTask, received > 0 ? .broken(Self.notTheFile) : .otherFile)
            } else if received > 0, !startOver() {
                // The whole file, whatever was asked for: a server without ranges. What is there is of no use.
                stop(dataTask, .disk(.other("The download's file could not be emptied.")))
            }
        case 416:
            stop(dataTask, .noSuchRange)
        default:
            stop(dataTask, .broken(verdictText(status)))
        }
        if verdict == nil, received == 0, status == 200 || status == 206 {
            // The file from its first byte: what the server calls this version is kept with the partial.
            validator = Self.validator(in: response as? HTTPURLResponse)
            Self.setValidator(validator, of: descriptor)
        }
        completionHandler(verdict == nil ? .allow : .cancel)
    }

    /// A strong entity tag, or else the date of the last change: what a later request for the rest can be tied to.
    private static func validator(in response: HTTPURLResponse?) -> String? {
        if let tag = response?.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\""), tag.count < 512 { return tag }
        if let date = response?.value(forHTTPHeaderField: "Last-Modified"), !date.isEmpty, date.count < 64 { return date }
        return nil
    }

    private static let validatorName = "org.duckdb.download.validator"

    /// Kept as an attribute of the partial itself: it is there as long as the bytes it is about, and no longer.
    private static func validator(of descriptor: Int32) -> String? {
        #if canImport(Darwin)
        var bytes = [UInt8](repeating: 0, count: 512)
        let count = fgetxattr(descriptor, validatorName, &bytes, bytes.count, 0, 0)
        guard count > 0 else { return nil }
        return String(bytes: bytes[..<count], encoding: .utf8)
        #else
        return nil
        #endif
    }

    private static func setValidator(_ validator: String?, of descriptor: Int32) {
        #if canImport(Darwin)
        guard descriptor >= 0 else { return }
        if let validator {
            let bytes = Array(validator.utf8)
            _ = fsetxattr(descriptor, validatorName, bytes, bytes.count, 0, 0)
        } else {
            _ = fremovexattr(descriptor, validatorName, 0)
        }
        #endif
    }

    private static let notTheFile = "the server answered with something else than the rest of the file."

    private func verdictText(_ status: Int) -> String {
        switch status {
        case 404, 410: return "the file is no longer where the catalogue says (the server answered \(status))."
        case 429, 500...599: return "the server is busy or out of order (it answered \(status)). Try again later."
        default: return "the server answered \(status)."
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard verdict == nil, !isCancelled else { return }
        guard received + Int64(data.count) <= total else {
            // More than the file has: not the file.
            stop(dataTask, .otherFile)
            return
        }
        guard isInPlace else {
            stop(dataTask, .removed)
            return
        }
        var problem: Int32 = 0
        for region in data.regions where problem == 0 {
            region.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        problem = errno
                        return
                    }
                    offset += written
                }
            }
        }
        if problem != 0 {
            // What was appended in part stays; the length of the file is what counts at the next start.
            stop(dataTask, .disk(problem == ENOSPC || problem == EDQUOT ? .diskFull : .other("The download could not be written: \(String(cString: strerror(problem)))")))
            return
        }
        hasher.update(data: data)
        received += Int64(data.count)
        report(.downloading(received: received, total: total, isPaused: false), false)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let attempt: Attempt
        if isCancelled {
            attempt = .cancelled
        } else if let verdict {
            attempt = verdict
        } else if let error {
            attempt = .broken(Self.words(for: error))
        } else if received < total {
            attempt = .broken("the connection ended before the file was whole.")
        } else {
            attempt = .whole
        }
        let continuation: CheckedContinuation<Attempt, Never>? = lock.withLock {
            self.task = nil
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(returning: attempt)
    }

    /// The system's sentence, as the rest of a sentence ("The download stopped: …").
    private static func words(for error: Error) -> String {
        let text = error.localizedDescription
        guard let first = text.first else { return "the connection broke." }
        // ("The Internet connection appears to be offline." keeps its capital I.)
        return text.hasPrefix("The ") ? first.lowercased() + text.dropFirst() : text
    }

    // MARK: files

    static func size(of file: URL) -> Int64 {
        var status = stat()
        return stat(file.path, &status) == 0 ? Int64(status.st_size) : 0
    }

    static func excludeFromBackup(_ file: URL) {
        #if canImport(Darwin)
        var file = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
        #endif
    }
}
