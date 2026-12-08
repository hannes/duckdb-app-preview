// Archives (zip, tar, tar.gz/tgz, tar.bz2, tar.xz, 7z): unpacked by the app into a folder of
// its own under its caches, so that what is inside can be looked at like a folder: a
// temporary place, swept when it has not been used. The archive itself is never changed and nothing is written
// beside it. A single compressed file (.csv.gz, .csv.zst) is no archive: DuckDB reads it.
//
// An archive is input nobody vouches for, so:
// - It is LISTED first (`/usr/bin/bsdtar -tvf`, libarchive, which is part of macOS and reads
//   all of these formats; nothing new is linked). From the listing: more files or more
//   bytes than the limits (10,000 files, 2 GB) are not unpacked unless the person says so;
//   an entry with an absolute path or with `..` in it refuses the whole archive; an
//   encrypted zip is said to be one and not attempted (the flag of its first entry).
// - It is unpacked by bsdtar into a new folder beside its final place, without owners,
//   permissions, ACLs, flags, extended attributes or Mac metadata (bsdtar itself refuses,
//   unless told otherwise with -P, absolute paths, `..` and writing through a link), while
//   a watch adds up what is written and ends the unpacking when it
//   is more than the listing declared (a zip bomb lies about its sizes) or more than the
//   limit. Then every link is removed (never followed), every file is made plain (0644, no
//   execute bit; folders 0755), and only then the folder is moved to its place. Nothing of
//   an archive is ever run.
// - An archive inside the archive stays an archive: one level is unpacked.
//
// The same archive (path, size, modification time) is not unpacked twice: the folder's name
// has their hash. Folders not used for a week are removed at launch (`sweep`); `clear`
// removes them all and `size` says what they take, for the Settings window.
#if canImport(CryptoKit)
import CryptoKit
#else
import SHA256Fallback
#endif
import Foundation

/// Starts a process. On Linux, with no signal blocked in it: a child has the signal mask of
/// the thread that starts it, and the threads of the system's pool block nearly all signals,
/// so a child started from one could not be asked to end (SIGTERM would wait for ever).
private func runUnmasked(_ process: Process) throws {
    #if canImport(Darwin)
    try process.run()
    #else
    var none = sigset_t(), before = sigset_t()
    sigemptyset(&none)
    pthread_sigmask(SIG_SETMASK, &none, &before)
    defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
    try process.run()
    #endif
}

public enum AskArchive {
    public struct Limits: Sendable, Equatable {
        public var files = 10_000
        public var bytes: Int64 = 2 << 30
        public init(files: Int = 10_000, bytes: Int64 = 2 << 30) {
            self.files = files
            self.bytes = bytes
        }
    }

    public struct Listing: Sendable, Equatable {
        public var files = 0
        public var bytes: Int64 = 0
        public var links = 0
        /// Everything the archive lists: files, folders, links and whatever else. What the limit on files counts.
        public var entries = 0
        /// Entries that would be written outside the folder: an absolute path, or `..` in it.
        public var escaping: [String] = []
    }

    public struct Unpacked: Sendable, Equatable {
        public var folder: String
        public var files: Int
        public var bytes: Int64
        /// It was there already: the same archive had been unpacked before.
        public var reused: Bool
    }

    public enum Failure: Error, Equatable, Sendable {
        case notAnArchive
        case encrypted
        case escapes([String])
        case overLimit(files: Int, bytes: Int64, limits: Limits)
        case grewPastItsListing
        /// The person stopped it, or the app is leaving.
        case stopped
        case failed(String)

        /// For the person.
        public func words(name: String) -> String {
            switch self {
            case .notAnArchive: return "\(name) is not an archive that can be unpacked here (zip, tar, tar.gz, tar.bz2, tar.xz, 7z)."
            case .encrypted: return "\(name) is protected with a password. It is not unpacked: unpack it yourself and drop the folder."
            case .escapes(let entries): return "\(name) is not unpacked: it has entries that would be written outside its folder (\(entries.prefix(3).joined(separator: ", ")))."
            case .overLimit(let files, let bytes, let limits):
                return "\(name) holds \(files.formatted()) files, \(ByteCount.text(bytes)) unpacked. That is more than is unpacked without asking (\(limits.files.formatted()) files, \(ByteCount.text(limits.bytes)))."
            case .stopped: return "Unpacking \(name) was stopped."
            case .grewPastItsListing: return "\(name) is not unpacked: it wrote more than it says it contains. What had been written was removed."
            case .failed(let why): return "\(name) could not be unpacked: \(why)"
            }
        }
    }

    public static let tool = "/usr/bin/bsdtar"
    /// How long an archive is looked through before it is unpacked. (To list a compressed tar, all of it is read:
    /// a few hundred bytes of one can stand for gigabytes of zeros, and hours of reading.)
    public static let listSeconds: TimeInterval = 30

    /// The tool's processes that are at work, so that leaving the app ends them: one that goes on unpacking after
    /// the app has gone is watched by nobody, and may write what it likes.
    public final class Running: @unchecked Sendable {
        public static let shared = Running()
        private let lock = NSLock()
        private var processes: [Process] = []
        public init() {}
        private var registered = false
        func add(_ process: Process) {
            lock.withLock {
                processes.append(process)
                guard self === Running.shared, !registered else { return }
                registered = true
                atexit { AskArchive.Running.shared.endAll() }
                // The app says so before it leaves (the name is AppKit's; this target is Foundation only).
                NotificationCenter.default.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: nil) { _ in AskArchive.Running.shared.endAll() }
            }
        }
        func remove(_ process: Process) { lock.withLock { processes.removeAll { $0 === process } } }
        var count: Int { lock.withLock { processes.count } }
        public func endAll() {
            for process in lock.withLock({ processes }) where process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
    /// What is unpacked without asking (a setting later).
    nonisolated(unsafe) public static var limits = Limits()

    /// Whether a name is an archive of a kind that is unpacked (a single compressed file is not).
    public static func isArchive(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return [".zip", ".tar", ".tgz", ".tar.gz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".tar.zst", ".7z"].contains { name.hasSuffix($0) }
    }

    /// Where unpacked archives are: the app's caches, unless a test says otherwise.
    public static var defaultRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("org.duckdb.DuckDB/Unpacked", isDirectory: true)
    }

    /// The folder of an archive as it is now: its name, and a hash of its path, size and modification time.
    public static func folder(for path: String, in root: URL) -> URL? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path), let size = attributes[.size] as? NSNumber else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let digest = SHA256.hash(data: Data("\(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)|\(size)|\(modified)".utf8))
        let hash = digest.prefix(5).map { String(format: "%02x", $0) }.joined()
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.replacingOccurrences(of: ".tar", with: "")
        let safe = String(base.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) ? Character($0) : "_" }.prefix(60))
        return root.appendingPathComponent("\(safe.isEmpty ? "archive" : safe)-\(hash)", isDirectory: true)
    }

    private static func run(_ arguments: [String], tool: String, running: Running, until stop: (@Sendable () -> Bool)? = nil) -> (status: Int32, output: String, stopped: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        var collected = Data()
        let lock = NSLock()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            lock.withLock { if collected.count < 8 << 20 { collected.append(data) } }
        }
        do { try runUnmasked(process) } catch { return (-1, error.localizedDescription, false) }
        running.add(process)
        defer { running.remove(process) }
        var stopped = false
        while process.isRunning {
            if let stop, stop() { stopped = true; process.terminate(); break }
            usleep(20_000)
        }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        let rest = (try? output.fileHandleForReading.readToEnd()) ?? nil
        lock.withLock { if let rest { collected.append(rest) } }
        return (process.terminationStatus, String(decoding: lock.withLock { collected }, as: UTF8.self), stopped)
    }

    /// A zip whose first entry is encrypted (bit 0 of its flags).
    static func isEncryptedZip(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 8)) ?? Data())
        return head.count >= 8 && head[0] == 0x50 && head[1] == 0x4B && head[2] == 0x03 && head[3] == 0x04 && head[6] & 1 == 1
    }

    /// What the archive says it contains, without unpacking anything.
    public static func list(_ path: String, seconds: TimeInterval = AskArchive.listSeconds, isCancelled: @escaping @Sendable () -> Bool = { false },
                            tool: String = AskArchive.tool, running: Running = .shared) throws -> Listing {
        guard isArchive(path), AskFileFacts.isRegularFile(path) else { throw Failure.notAnArchive }
        if isEncryptedZip(path) { throw Failure.encrypted }
        let began = Date()
        let listed = run(["-tvf", path], tool: tool, running: running) { isCancelled() || Date().timeIntervalSince(began) > seconds }
        if listed.stopped { throw isCancelled() ? Failure.stopped : Failure.failed("it takes too long to look through") }
        guard listed.status == 0 else {
            let said = listed.output.lowercased()
            if said.contains("encrypt") || said.contains("passphrase") { throw Failure.encrypted }
            throw Failure.failed(listed.output.split(separator: "\n").last.map(String.init) ?? "bsdtar ended with \(listed.status)")
        }
        var listing = Listing()
        // "-rw-r--r--  0 user group     1234 Jan  1 12:00 name" (a link: "name -> target"). The size is the number before
        // the date, wherever that is: the names of an owner and a group may have spaces in them.
        let sized = try? NSRegularExpression(pattern: " ([0-9]+) [A-Z][a-z]{2} +[0-9]{1,2} +(?:[0-9]{2}:[0-9]{2}|[0-9]{4}) ")
        for line in listed.output.split(separator: "\n") {
            guard let mode = line.first, "-dlhbcps".contains(mode) else { continue }
            // Every entry counts, whatever it is and whether or not its line can be read: a folder and a link are written as a file is.
            listing.entries += 1
            let text = String(line) as NSString
            guard let match = sized?.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length)) else { continue }
            let size = Int64(text.substring(with: match.range(at: 1))) ?? 0
            var name = text.substring(from: match.range.location + match.range.length)
            if mode == "l" || mode == "h" {
                listing.links += 1
                if let arrow = name.range(of: " -> ") ?? name.range(of: " link to ") { name = String(name[..<arrow.lowerBound]) }
            }
            if name.hasPrefix("/") || name.split(separator: "/").contains("..") { listing.escaping.append(name) }
            guard mode == "-" else { continue }
            listing.files += 1
            listing.bytes += size
        }
        // (A listing longer than is kept of it: what it goes on to say is not known.)
        if listed.output.utf8.count >= 8 << 20 { throw Failure.failed("it lists more than can be looked through") }
        return listing
    }

    private static func written(in folder: URL) -> Int64 { everything(in: folder).bytes }

    /// The bytes of the files below a folder, and how many entries of any kind there are.
    private static func everything(in folder: URL) -> (bytes: Int64, entries: Int) {
        var total: Int64 = 0, entries = 0
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: []) else { return (0, 0) }
        for case let url as URL in walker {
            entries += 1
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
        }
        return (total, entries)
    }

    /// Unpacks an archive into its folder under `root` (or says that it is there already).
    /// Blocking: call it off the main thread. `anyway`: the person said to unpack what is over the limits.
    /// `isCancelled`: the person stopped the turn; the tool is ended and what it had written removed.
    public static func unpack(_ path: String, root: URL = defaultRoot, limits: Limits = AskArchive.limits, anyway: Bool = false,
                              isCancelled: @escaping @Sendable () -> Bool = { false }, tool: String = AskArchive.tool, running: Running = .shared) throws -> Unpacked {
        let manager = FileManager.default
        guard let target = folder(for: path, in: root) else { throw Failure.notAnArchive }
        let marker = target.appendingPathComponent(".unpacked")
        if let note = try? String(contentsOf: marker, encoding: .utf8) {
            // Used again: it stays for another week.
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
            let parts = note.split(separator: " ")
            return Unpacked(folder: target.path, files: Int(parts.first ?? "") ?? 0, bytes: Int64(parts.dropFirst().first ?? "") ?? 0, reused: true)
        }
        let listing = try list(path, isCancelled: isCancelled, tool: tool, running: running)
        guard listing.escaping.isEmpty else { throw Failure.escapes(listing.escaping) }
        if !anyway, listing.entries > limits.files || listing.bytes > limits.bytes { throw Failure.overLimit(files: max(listing.files, listing.entries), bytes: listing.bytes, limits: limits) }

        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".unpacking-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        // More than it declared (with a little room for how sizes are rounded), or more than the limit it was let in under.
        let most = max(listing.bytes + listing.bytes / 20 + (1 << 20), 0)
        let ceiling = anyway ? most : min(most, limits.bytes + (1 << 20))
        // (And more entries than it listed, with a few to spare for folders that are made on the way: empty ones take no bytes.)
        let mostEntries = listing.entries * 2 + 64
        let outcome = run(["-xf", path, "-C", staging.path, "--no-same-owner", "--no-same-permissions", "--no-acls", "--no-fflags", "--no-xattrs", "--no-mac-metadata"], tool: tool, running: running) {
            if isCancelled() { return true }
            let there = everything(in: staging)
            return there.bytes > ceiling || there.entries > mostEntries
        }
        func giveUp(_ failure: Failure) -> Failure {
            try? manager.removeItem(at: staging)
            return failure
        }
        if outcome.stopped, isCancelled() { throw giveUp(.stopped) }
        if outcome.stopped || written(in: staging) > ceiling { throw giveUp(.grewPastItsListing) }
        guard outcome.status == 0 else {
            let said = outcome.output.lowercased()
            throw giveUp(said.contains("encrypt") || said.contains("passphrase") ? .encrypted : .failed(outcome.output.split(separator: "\n").last.map(String.init) ?? "bsdtar ended with \(outcome.status)"))
        }
        // Plain files and folders only: links go (never followed), nothing can be run.
        var files = 0
        var bytes: Int64 = 0
        var links: [URL] = []
        if let walker = manager.enumerator(at: staging, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey], options: []) {
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey])
                if values?.isSymbolicLink == true { links.append(url); walker.skipDescendants(); continue }
                if values?.isDirectory == true { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path); continue }
                guard values?.isRegularFile == true else { links.append(url); continue }       // (a device, a pipe: nothing that belongs here)
                try? manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
                files += 1
                bytes += Int64(values?.fileSize ?? 0)
            }
        }
        for link in links { try? manager.removeItem(at: link) }
        try Data("\(files) \(bytes) \(path)".utf8).write(to: staging.appendingPathComponent(".unpacked"))
        try? manager.removeItem(at: target)
        do { try manager.moveItem(at: staging, to: target) } catch { throw giveUp(.failed(error.localizedDescription)) }
        return Unpacked(folder: target.path, files: files, bytes: bytes, reused: false)
    }

    /// The folder of an archive that has been unpacked and has not changed since; `nil` otherwise.
    public static func unpackedFolder(of path: String, root: URL = defaultRoot) -> String? {
        guard let target = folder(for: path, in: root), FileManager.default.fileExists(atPath: target.appendingPathComponent(".unpacked").path) else { return nil }
        return target.path
    }

    /// What the unpacked archives take on disk.
    public static func size(root: URL = defaultRoot) -> Int64 { written(in: root) }

    /// Removes every unpacked archive ("Clear Unpacked Files").
    public static func clear(root: URL = defaultRoot) {
        for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: folder) }
    }

    /// At launch: what was not used for `days`, and what an unpacking that was cut short left.
    public static func sweep(root: URL = defaultRoot, olderThan days: Double = 7, now: Date = Date()) {
        for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let marker = folder.appendingPathComponent(".unpacked")
            let used = ((try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date)
                ?? ((try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date) ?? .distantPast
            let unfinished = folder.lastPathComponent.hasPrefix(".unpacking-")
            if now.timeIntervalSince(used) > (unfinished ? 3600 : days * 86_400) { try? FileManager.default.removeItem(at: folder) }
        }
    }
}
