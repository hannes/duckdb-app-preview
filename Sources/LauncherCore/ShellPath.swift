// How `duckdb` is put on the user's shell PATH: which startup file, the three marked lines,
// writing them, when to look into it at all, what the question says. (What is found, and
// what is done about it, is PathCheck.) No AppKit, no global state: the home directory and
// the files are arguments, so the tests (Tests/LauncherCoreTests) run all of it against
// temporary directories.
import Foundation

public enum ShellPath {
    // MARK: which shell

    public enum Shell: String, Equatable, Sendable, CaseIterable {
        case zsh, bash, fish

        /// From the path of the login shell ("/bin/zsh", "/opt/homebrew/bin/fish"). Any other
        /// shell (sh, tcsh, nu, ...) is not known here and the app does not offer anything.
        public init?(shellPath: String) {
            switch (shellPath as NSString).lastPathComponent {
            case "zsh": self = .zsh
            case "bash": self = .bash
            case "fish": self = .fish
            default: return nil
            }
        }
    }

    // MARK: the PATH as text

    /// "a:b::c" -> ["a", "b", "c"]. Empty entries (which mean the current directory) are dropped.
    public static func pathEntries(_ path: String) -> [String] {
        path.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
    }

    private static func normalized(_ directory: String) -> String {
        var d = (directory as NSString).standardizingPath
        while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        return d
    }

    // MARK: whether to ask

    public struct Situation: Equatable, Sendable {
        public var bundlePath: String
        public var homeDirectory: String
        public var isTranslocated: Bool
        /// The app's own version (CFBundleShortVersionString). Only ever compared for being the same.
        public var appVersion: String
        /// "Do not ask again" was chosen.
        public var suppressed: Bool
        /// The version at which "Not Now" was last chosen.
        public var declinedVersion: String?
        /// The directory that is known to be on the PATH already (found there, or added by the app).
        public var knownOnPathDirectory: String?

        public init(bundlePath: String, homeDirectory: String, isTranslocated: Bool, appVersion: String,
                    suppressed: Bool, declinedVersion: String?, knownOnPathDirectory: String?) {
            self.bundlePath = bundlePath
            self.homeDirectory = homeDirectory
            self.isTranslocated = isTranslocated
            self.appVersion = appVersion
            self.suppressed = suppressed
            self.declinedVersion = declinedVersion
            self.knownOnPathDirectory = knownOnPathDirectory
        }
    }

    /// The directory that goes on the PATH: Contents/Helpers/bin, which holds one file,
    /// `duckdb`: a small program that becomes the CLI (Contents/Helpers/duckdb) and, for
    /// someone at a terminal, lets the app look for an update once a day
    /// (Sources/duckdb-path/duckdb-path.c).
    public static func pathDirectory(bundlePath: String) -> String {
        normalized(bundlePath) + "/Contents/Helpers/bin"
    }

    /// Whether the PATH is looked into at this launch at all. Only from the place the app is
    /// installed in, /Applications or ~/Applications: a PATH entry that points into a disk
    /// image, a translocated copy or a build folder would soon point at nothing. Not after
    /// "Do not ask again"; after "Not Now" (or a startup file that could not be written) not
    /// again until the app's version has changed; and not once `duckdb`
    /// is known to be this app's where the app is now (found so, or put there by the app):
    /// whoever deletes the three lines after that has undone it, and it stays undone.
    public static func shouldLook(_ s: Situation) -> Bool {
        guard PathCheck.isInstalled(bundlePath: s.bundlePath, homeDirectory: s.homeDirectory, isTranslocated: s.isTranslocated) else { return false }
        if s.suppressed { return false }
        if let declined = s.declinedVersion, declined == s.appVersion { return false }
        if let known = s.knownOnPathDirectory, normalized(known) == pathDirectory(bundlePath: s.bundlePath) { return false }
        return true
    }

    // MARK: the startup file and what goes into it

    /// The file the block is written to, and why this one.
    ///
    /// zsh: `.zshrc` in ZDOTDIR (else the home directory). Every terminal window is an
    ///   interactive shell and reads it, and it is read AFTER `.zprofile`, where Homebrew and
    ///   others set up their PATH: a line at the end of `.zshrc` is the last word, so that
    ///   "Add to PATH" really makes the app's duckdb the one that runs.
    /// bash: the file a login shell reads, which is what Terminal starts: the first that exists
    ///   of `.bash_profile`, `.bash_login`, `.profile` (bash reads only the first it finds;
    ///   creating a `.bash_profile` next to an existing `.profile` would switch that one off).
    ///   If none exists, `.bash_profile`.
    /// fish: a file of its own, `conf.d/duckdb.fish` in fish's configuration directory
    ///   (XDG_CONFIG_HOME, else ~/.config): fish reads every file there, and removing the file
    ///   undoes it.
    public static func startupFile(for shell: Shell, homeDirectory: String, zdotdir: String?, xdgConfigHome: String?,
                                   exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        let home = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        switch shell {
        case .zsh:
            let base = (zdotdir?.hasPrefix("/") ?? false) ? URL(fileURLWithPath: zdotdir!, isDirectory: true) : home
            return base.appendingPathComponent(".zshrc")
        case .bash:
            for name in [".bash_profile", ".bash_login", ".profile"] {
                let candidate = home.appendingPathComponent(name)
                if exists(candidate.path) { return candidate }
            }
            return home.appendingPathComponent(".bash_profile")
        case .fish:
            let config = (xdgConfigHome?.hasPrefix("/") ?? false) ? URL(fileURLWithPath: xdgConfigHome!, isDirectory: true)
                                                                   : home.appendingPathComponent(".config")
            return config.appendingPathComponent("fish/conf.d/duckdb.fish")
        }
    }

    public static let blockBegin = "# >>> DuckDB.app >>>"
    public static let blockEnd = "# <<< DuckDB.app <<<"

    /// `text` as one single-quoted word for sh, bash, zsh and fish.
    static func singleQuoted(_ text: String, for shell: Shell) -> String {
        switch shell {
        case .zsh, .bash: return "'" + text.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
        case .fish: return "'" + text.replacingOccurrences(of: "\\", with: "\\\\", options: .literal).replacingOccurrences(of: "'", with: "\\'", options: .literal) + "'"
        }
    }

    /// The one line that does the work. The directory goes to the FRONT of the PATH: whoever
    /// says yes wants `duckdb` to be this one, also when another duckdb is installed elsewhere.
    public static func pathLine(directory: String, for shell: Shell) -> String {
        switch shell {
        case .zsh, .bash: return "export PATH=" + singleQuoted(directory, for: shell) + ":\"$PATH\""
        case .fish: return "fish_add_path --global --prepend " + singleQuoted(directory, for: shell)
        }
    }

    /// The marked block: a line that says who put it there and how to undo it, the line itself,
    /// and a closing line by which the block is found again.
    public static func block(directory: String, for shell: Shell) -> String {
        [blockBegin + " added by DuckDB.app so that `duckdb` runs the DuckDB inside it; delete these three lines to undo",
         pathLine(directory: directory, for: shell),
         blockEnd].joined(separator: "\n") + "\n"
    }

    private enum Located { case none, damaged, at(Range<Int>) }

    /// Where the app's block is in the bytes of a startup file: from its opening marker at
    /// the start of a line to the end of the line with the closing one.
    private static func locateBlock(in bytes: [UInt8]) -> Located {
        let lineFeed = UInt8(ascii: "\n"), carriageReturn = UInt8(ascii: "\r")
        func find(_ text: String, from start: Int) -> Int? {
            let needle = Array(text.utf8)
            guard bytes.count >= needle.count, start <= bytes.count - needle.count else { return nil }
            for index in start...(bytes.count - needle.count) where bytes[index] == needle[0] {
                if bytes[index..<(index + needle.count)].elementsEqual(needle) { return index }
            }
            return nil
        }
        var begin: Int?
        var from = 0
        while let found = find(blockBegin, from: from) {
            if found == 0 || bytes[found - 1] == lineFeed { begin = found; break }
            // With nothing but spaces before it on its line: the block, moved in by hand (into an `if`, say). It is
            // the person's now; taken for no block at all, a second one was added below it.
            var before = found - 1
            while before >= 0, bytes[before] == UInt8(ascii: " ") || bytes[before] == UInt8(ascii: "\t") { before -= 1 }
            if before < 0 || bytes[before] == lineFeed { return .damaged }
            from = found + 1
        }
        guard let begin else { return .none }
        guard let end = find(blockEnd, from: begin + blockBegin.utf8.count) else { return .damaged }
        var after = end + blockEnd.utf8.count
        if after + 1 < bytes.count, bytes[after] == carriageReturn, bytes[after + 1] == lineFeed { after += 1 }
        // The app's block is three lines: the opening one, the one line the app writes, the closing marker and
        // nothing else on its line. Whatever else stands between the markers is the person's (a line added, the
        // line rewritten, a closing marker that is words in a later comment): not the app's to replace.
        guard after == bytes.count || bytes[after] == lineFeed, end > begin, bytes[end - 1] == lineFeed else { return .damaged }
        let lines = bytes[begin..<(end - 1)].split(separator: lineFeed, omittingEmptySubsequences: false).map { line in
            String(decoding: line.last == carriageReturn ? line.dropLast() : line, as: UTF8.self)
        }
        guard lines.count == 2, isPathLine(lines[1]) else { return .damaged }
        if after < bytes.count { after += 1 }
        return .at(begin..<after)
    }

    /// A line as `pathLine` writes it, for whatever directory.
    private static func isPathLine(_ line: String) -> Bool {
        (line.hasPrefix("export PATH='") && line.hasSuffix("':\"$PATH\"")) || (line.hasPrefix("fish_add_path --global --prepend '") && line.hasSuffix("'") && line.count > 35)
    }

    /// Whether the startup file with this content has the app's block, and whether it is
    /// `block` (the one for where the app is now) or one for another place.
    public static func blockState(in content: String, block: String) -> PathCheck.Block {
        let bytes = Array(content.utf8)
        switch locateBlock(in: bytes) {
        case .none: return .none
        case .damaged: return .damaged
        case .at(let range): return bytes[range].elementsEqual(block.utf8) ? .here : .elsewhere
        }
    }

    /// `content` with the block in it: appended at the end (after a blank line, and after a
    /// line break if the file does not end in one); or, if a block of ours is already there,
    /// that block replaced in place (the app has moved). Returns nil when nothing has to change:
    /// doing it twice is doing it once.
    ///
    /// A block starts where a line starts with the opening marker; the marker somewhere
    /// inside a line of the user's own is not one. Lines may end in CR LF (the block itself
    /// always has plain line ends, which is what a shell wants).
    public static func applying(block: String, to content: String) -> String? {
        // On bytes, not Characters: to a Swift String "\r\n" is one Character, and a search
        // for "\n" does not find it. (With that, replacing a block in a file with CR LF line
        // ends took everything before the block with it.)
        let bytes = Array(content.utf8)
        let lineFeed = UInt8(ascii: "\n"), carriageReturn = UInt8(ascii: "\r")
        switch locateBlock(in: bytes) {
        case .damaged:
            return nil        // someone edited it; leave the file alone
        case .at(let range):
            if bytes[range].elementsEqual(block.utf8) { return nil }
            return String(decoding: bytes[..<range.lowerBound] + Array(block.utf8) + bytes[range.upperBound...], as: UTF8.self)
        case .none:
            break
        }
        if bytes.isEmpty { return block }
        var out = bytes
        if out.last != lineFeed { out.append(lineFeed) }
        // A blank line before the block: the file ends in two line ends (LF LF, or LF CR LF).
        let beforeLast = out.dropLast().last
        let blank = beforeLast == lineFeed || (beforeLast == carriageReturn && out.dropLast(2).last == lineFeed)
        if !blank { out.append(lineFeed) }
        return String(decoding: out + Array(block.utf8), as: UTF8.self)
    }

    public enum WriteOutcome: Equatable, Sendable { case written, alreadyThere }

    /// Puts the block into the startup file. Creates the file (and for fish its folder) when
    /// it is not there. A startup file that is a symbolic link (into a dotfiles repository,
    /// say) stays one: the file it points to is the one that is rewritten. The file is replaced
    /// in one step and keeps its permissions and extended attributes; a file with several
    /// names (hard links) is written in place instead, so that all of them see the change.
    /// A file without write permission is not changed (an error).
    @discardableResult
    public static func addBlock(_ block: String, toStartupFile file: URL, fileManager: FileManager = .default) throws -> WriteOutcome {
        let target = file.resolvingSymlinksInPath()
        let exists = fileManager.fileExists(atPath: target.path)
        let content: String
        // (A file that is not UTF-8, a line in an older encoding, is read byte for byte and written back the same way:
        // the block is plain ASCII, and the rest of the file stays as it is.)
        var encoding = String.Encoding.utf8
        if exists {
            let data = try Data(contentsOf: target)
            if let text = String(data: data, encoding: .utf8) {
                content = text
            } else if !data.contains(0), let text = String(data: data, encoding: .isoLatin1) {      // (a zero byte: no text of any kind)
                content = text
                encoding = .isoLatin1
            } else {
                throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: target.path])
            }
        } else {
            content = ""
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        guard let updated = applying(block: block, to: content) else { return .alreadyThere }
        let attributes = exists ? try fileManager.attributesOfItem(atPath: target.path) : [:]
        if let names = attributes[.referenceCount] as? NSNumber, names.intValue > 1 {
            // The file has another name as well (a hard link, from a dotfiles folder say).
            // Putting a new file in its place would leave that other name with the old
            // content, so this one is written where it is: the new content over the old
            // from the start (when the block is appended, that is the old content again and
            // then the block), then cut to its length.
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            guard let data = updated.data(using: encoding) else { throw CocoaError(.fileWriteInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: target.path]) }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            return .written
        }
        let permissions = attributes[.posixPermissions] as? NSNumber
        let staging = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).duckdb-app-\(UUID().uuidString)")
        do {
            guard let data = updated.data(using: encoding) else { throw CocoaError(.fileWriteInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: target.path]) }
            try data.write(to: staging)
            try fileManager.setAttributes([.posixPermissions: permissions ?? NSNumber(value: 0o644)], ofItemAtPath: staging.path)
            if exists {
                _ = try fileManager.replaceItemAt(target, withItemAt: staging)
            } else {
                try fileManager.moveItem(at: staging, to: target)
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        return .written
    }

    // MARK: what the alert says

    /// The path as people write it: with ~ for the home directory.
    public static func abbreviated(_ path: String, homeDirectory: String) -> String {
        let home = normalized(homeDirectory)
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    public static let alertTitle = "Add duckdb to your shell PATH?"

    /// The explanation under the title. `otherDuckDB` is what `duckdb` runs today: the alert
    /// is only shown when there is one.
    public static func alertText(startupFile: String, directory: String, otherDuckDB: String, homeDirectory: String) -> String {
        "Your PATH already has a duckdb: \(abbreviated(otherDuckDB, homeDirectory: homeDirectory)).\n\n"
            + "\(AppIdentity.name) can add one line to \(abbreviated(startupFile, homeDirectory: homeDirectory)) that puts "
            + "\(abbreviated(directory, homeDirectory: homeDirectory)) at the front of your PATH. "
            + "After that, typing duckdb in a new terminal window runs the DuckDB in this app; the other one stays where it is. "
            + "To undo it, delete that line."
    }
}
