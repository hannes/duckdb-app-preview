// Where the app is, whether to offer moving it to the Applications folder, and the move itself.
// No AppKit and no global state: everything takes its inputs as arguments, so that the tests
// (Tests/LauncherCoreTests) can run it against temporary directories.
import Foundation

public enum InstallLocation {
    /// What is known about the place the app is running from.
    public struct Facts: Equatable, Sendable {
        /// The bundle as the process sees it (for a translocated app: the temporary path).
        public var bundlePath: String
        public var homeDirectory: String
        /// macOS runs the app from a temporary read-only copy ("App Translocation").
        public var isTranslocated: Bool
        /// The volume the bundle is on cannot be written to (a mounted disk image is like that).
        public var volumeIsReadOnly: Bool

        public init(bundlePath: String, homeDirectory: String, isTranslocated: Bool, volumeIsReadOnly: Bool) {
            self.bundlePath = bundlePath
            self.homeDirectory = homeDirectory
            self.isTranslocated = isTranslocated
            self.volumeIsReadOnly = volumeIsReadOnly
        }
    }

    /// `path` is `directory` itself or something inside it. Plain string logic on standardized paths.
    public static func isInside(_ path: String, directory: String) -> Bool {
        let p = (path as NSString).standardizingPath
        var d = (directory as NSString).standardizingPath
        if p == d { return true }
        if !d.hasSuffix("/") { d += "/" }
        return p.hasPrefix(d)
    }

    /// The translocation directory is recognisable by its path; the system call
    /// (SecTranslocateIsTranslocatedURL) is asked as well, by the app.
    public static func looksTranslocated(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    /// Whether to ask "Move DuckDB to the Applications folder?".
    ///
    /// Yes when the app runs from where it was downloaded to and cannot stay or update itself:
    /// translocated (a downloaded app opened before it was moved: from the mounted disk image,
    /// from Downloads, ...), or on a read-only volume (the disk image, when the image carries
    /// no quarantine and so nothing is translocated). Never when it already is in /Applications or
    /// ~/Applications, and not for a copy that someone put elsewhere on a writable disk on
    /// purpose (a build directory, a tools folder): that is their choice, and the updater
    /// works there.
    public static func shouldOfferMove(_ facts: Facts) -> Bool {
        if facts.isTranslocated || looksTranslocated(facts.bundlePath) { return true }
        if isInside(facts.bundlePath, directory: "/Applications") { return false }
        if isInside(facts.bundlePath, directory: facts.homeDirectory + "/Applications") { return false }
        return facts.volumeIsReadOnly
    }

    /// The folder the app is moved to: the first of `candidates` (normally /Applications, then
    /// ~/Applications) that is, or can be made, a writable directory.
    public static func destinationDirectory(candidates: [URL], fileManager: FileManager = .default) -> URL? {
        for candidate in candidates {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue && fileManager.isWritableFile(atPath: candidate.path) { return candidate }
            } else if (try? fileManager.createDirectory(at: candidate, withIntermediateDirectories: true)) != nil {
                return candidate
            }
        }
        return nil
    }

    public enum MoveError: Error, Equatable, LocalizedError {
        case sourceIsNotAnApp(String)
        case sourceIsDestination(String)

        public var errorDescription: String? {
            switch self {
            case .sourceIsNotAnApp(let path): return "\(path) is not an application."
            case .sourceIsDestination(let path): return "The application already is at \(path)."
            }
        }
    }

    /// Copies the bundle at `source` into `directory` and returns where it is now. An
    /// application of the same name that is already there is replaced, in one step, only once
    /// the copy is complete: a failed copy leaves what was there untouched. (A program still
    /// running from the replaced bundle keeps its files until it exits.) The quarantine
    /// attribute is removed from the copy: the person has just approved the app and asked for
    /// it to be installed. The source is left where it is (it may be on a read-only disk image).
    @discardableResult
    public static func install(source: URL, into directory: URL, fileManager: FileManager = .default) throws -> URL {
        var isDirectory: ObjCBool = false
        guard source.pathExtension == "app", fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw MoveError.sourceIsNotAnApp(source.path)
        }
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        if destination.resolvingSymlinksInPath().path == source.resolvingSymlinksInPath().path {
            throw MoveError.sourceIsDestination(destination.path)
        }
        let stagingPrefix = ".\(source.lastPathComponent).installing-"
        removeLeftovers(of: stagingPrefix, in: directory, fileManager: fileManager)
        let staging = directory.appendingPathComponent(stagingPrefix + UUID().uuidString)
        do {
            try fileManager.copyItem(at: source, to: staging)
            removeQuarantine(at: staging, fileManager: fileManager)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fileManager.moveItem(at: staging, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        return destination
    }

    /// A move that was cut short (the app was force quit, the Mac lost power) leaves its
    /// half-copied bundle behind, hidden: it is removed by the next move. Only what has not
    /// been touched for an hour: a younger one may be another copy of the app at work.
    static func removeLeftovers(of prefix: String, in directory: URL, olderThan age: TimeInterval = 3600,
                                fileManager: FileManager = .default) {
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) {
            let path = directory.appendingPathComponent(name).path
            guard let modified = (try? fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > age else { continue }
            try? fileManager.removeItem(atPath: path)
        }
    }

    /// Removes com.apple.quarantine from `root` and everything in it. Returns how many items had it.
    @discardableResult
    public static func removeQuarantine(at root: URL, fileManager: FileManager = .default) -> Int {
        var removed = 0
        func strip(_ path: String) {
            if removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 { removed += 1 }
        }
        strip(root.path)
        if let walker = fileManager.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                strip(root.path + "/" + relative)
            }
        }
        return removed
    }

    /// Whether the bundle sits at the top of the volume mounted at `volumePath`, as the app
    /// does on its disk image ("/Volumes/DuckDB 0.1.3/DuckDB.app"). Only such a volume is
    /// ejected after a move; deciding that it is a disk image is the app's part.
    public static func bundle(_ bundlePath: String, isAtTopOfVolume volumePath: String) -> Bool {
        let volume = (volumePath as NSString).standardizingPath
        guard volume != "/", bundlePath.hasSuffix(".app") else { return false }
        return ((bundlePath as NSString).standardizingPath as NSString).deletingLastPathComponent == volume
    }
}

// MARK: - what the alert says

extension InstallLocation {
    public static let moveAlertTitle = "Move \(AppIdentity.name) to the Applications folder?"

    /// The explanation under the title.
    /// - fromDiskImage: the app runs from a mounted disk image (else: from wherever it was downloaded to).
    /// - destinationDirectory: where it will go, "/Applications" normally.
    /// - existingVersion: the version of a DuckDB.app that is already there, "" if unknown, nil if there is none.
    public static func moveAlertText(fromDiskImage: Bool, destinationDirectory: String, existingVersion: String?, homeDirectory: String) -> String {
        var text = fromDiskImage
            ? "\(AppIdentity.name) is running from its disk image. "
            : "\(AppIdentity.name) is running from the place it was downloaded to. "
        text += "In the Applications folder it is still there after the disk image is gone, and it can keep itself up to date."
        if (destinationDirectory as NSString).standardizingPath != "/Applications" {
            text += "\n\nIt will be put in \(ShellPath.abbreviated(destinationDirectory, homeDirectory: homeDirectory))."
        }
        if let existing = existingVersion {
            text += "\n\nThe \(AppIdentity.name) that is already there" + (existing.isEmpty ? "" : " (version \(existing))") + " will be replaced."
        }
        return text
    }
}
