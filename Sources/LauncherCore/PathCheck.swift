// "Is `duckdb` in the person's shell this app's, and if not, what is done about it?" Found
// out without running a shell: from the startup files as text, from the PATH of the
// environment the app has asked the login shell for anyway (LoginEnvironment: a login shell
// that is not interactive), and from the usual places a duckdb is installed to. An
// interactive shell was run for this until build 2.0.1.5; it read every startup file, took
// up to five seconds, and the first window waited for it.
//
// What that costs in accuracy, and is accepted: a duckdb in a directory that only
// .zshrc (or .bashrc) puts on the PATH, and that is none of the usual places, is not seen;
// the app then adds itself without asking, as it does when there is no duckdb at all.
//
// No AppKit, no global state: the files are behind a protocol, so the tests run all of it
// against files that exist only in the test. When it happens (after the first window, once
// per launch) is PathCheckSequence, below; what an answer to the question means, PathQuestion.
import Foundation

public enum PathCheck {
    // MARK: the files

    public protocol Files {
        /// The file's text; nil when there is no such file, or it is not text.
        func text(atPath path: String) -> String?
        /// A file (not a directory) that may be executed; links are followed.
        func isExecutableFile(atPath path: String) -> Bool
        /// The names in the directory; none when it is not there.
        func names(inDirectory path: String) -> [String]
        /// The path with links resolved; the path itself when it cannot be.
        func canonical(_ path: String) -> String
    }

    public struct RealFiles: Files {
        public init() {}
        public func text(atPath path: String) -> String? {
            // (A startup file is small. Something huge under that name is not read.)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: Paths.canonical(path)))?[.size] as? NSNumber,
                  size.intValue <= 4 << 20, let data = FileManager.default.contents(atPath: path) else { return nil }
            // (Not UTF-8, a line in an older encoding: byte for byte, so that what is plain ASCII in it, the app's block, is seen.)
            return String(data: data, encoding: .utf8) ?? (data.contains(0) ? nil : String(data: data, encoding: .isoLatin1))
        }
        public func isExecutableFile(atPath path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        }
        public func names(inDirectory path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        }
        public func canonical(_ path: String) -> String { Paths.canonical(path) }
    }

    // MARK: what is looked at

    public struct Surroundings: Equatable, Sendable {
        public var bundlePath: String
        public var homeDirectory: String
        public var isTranslocated: Bool
        /// The account's login shell ("/bin/zsh").
        public var shellPath: String
        /// zsh's ZDOTDIR and fish's XDG_CONFIG_HOME, as the environment has them.
        public var zdotdir: String?
        public var xdgConfigHome: String?
        /// The PATH of the environment the login shell gave (LoginEnvironment); nil when
        /// there is none.
        public var loginPath: [String]?

        public init(bundlePath: String, homeDirectory: String, isTranslocated: Bool, shellPath: String,
                    zdotdir: String?, xdgConfigHome: String?, loginPath: [String]?) {
            self.bundlePath = bundlePath
            self.homeDirectory = homeDirectory
            self.isTranslocated = isTranslocated
            self.shellPath = shellPath
            self.zdotdir = zdotdir
            self.xdgConfigHome = xdgConfigHome
            self.loginPath = loginPath
        }
    }

    /// The app's three marked lines in the startup file.
    public enum Block: Equatable, Sendable {
        case none
        /// There, and for this app where it is now.
        case here
        /// There, for another place: the app was moved, or another copy wrote it.
        case elsewhere
        /// The opening line without the closing one: someone edited it.
        case damaged
    }

    /// The person's shell has a `duckdb` of its own making, which wins over any PATH.
    public struct ShellDefinition: Equatable, Sendable {
        public enum Kind: String, Equatable, Sendable { case alias, function }
        public var kind: Kind
        /// The file that defines it.
        public var file: String
        public init(kind: Kind, file: String) {
            self.kind = kind
            self.file = file
        }
    }

    public struct Found: Equatable, Sendable {
        public var shell: ShellPath.Shell
        /// The startup file the block is in, or would go to.
        public var file: String
        /// What the block puts on the PATH: this app's Contents/Helpers/bin.
        public var directory: String
        public var block: Block
        public var definition: ShellDefinition?
        /// The login shell's PATH already runs this app's duckdb (a line of the person's
        /// own, a link to it).
        public var isFirstOnLoginPath: Bool
        /// Another duckdb: the first on the login shell's PATH, else in one of the usual places.
        public var other: String?
    }

    public enum Finding: Equatable, Sendable {
        /// Not in an Applications folder: a PATH entry pointing here would soon point at nothing.
        case notInstalled
        /// The login shell is not zsh, bash or fish.
        case unknownShell(String)
        case found(Found)
    }

    /// Where a duckdb usually is when it is not this app's: what DuckDB's install script
    /// (~/.duckdb/cli/latest, and the link it offers in ~/.local/bin), Homebrew and people
    /// themselves use. Looked at whether or not the login shell's PATH has them: .zshrc may.
    public static func usualPlaces(homeDirectory: String) -> [String] {
        let home = normalized(homeDirectory)
        return [home + "/.local/bin", home + "/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.duckdb/cli/latest"]
    }

    public static func isInstalled(bundlePath: String, homeDirectory: String, isTranslocated: Bool) -> Bool {
        if isTranslocated || InstallLocation.looksTranslocated(bundlePath) { return false }
        return InstallLocation.isInside(bundlePath, directory: "/Applications")
            || InstallLocation.isInside(bundlePath, directory: homeDirectory + "/Applications")
    }

    /// Reads; changes nothing, runs nothing. (`usualPlaces` is an argument for the tests,
    /// which must not depend on what is installed on the Mac they run on.)
    public static func look(_ s: Surroundings, files: Files = RealFiles(), usualPlaces: [String]? = nil) -> Finding {
        guard isInstalled(bundlePath: s.bundlePath, homeDirectory: s.homeDirectory, isTranslocated: s.isTranslocated) else { return .notInstalled }
        guard let shell = ShellPath.Shell(shellPath: s.shellPath) else { return .unknownShell(s.shellPath) }
        let directory = ShellPath.pathDirectory(bundlePath: s.bundlePath)
        let file = ShellPath.startupFile(for: shell, homeDirectory: s.homeDirectory, zdotdir: s.zdotdir, xdgConfigHome: s.xdgConfigHome,
                                         exists: { files.text(atPath: $0) != nil || files.names(inDirectory: ($0 as NSString).deletingLastPathComponent).contains(($0 as NSString).lastPathComponent) }).path
        let block = files.text(atPath: file).map { ShellPath.blockState(in: $0, block: ShellPath.block(directory: directory, for: shell)) } ?? .none

        var definition: ShellDefinition?
        for candidate in filesTheShellReads(shell, s) {
            if let text = files.text(atPath: candidate), let kind = definitionOfDuckDB(in: text, shell: shell) {
                definition = ShellDefinition(kind: kind, file: candidate)
                break
            }
        }
        if definition == nil, shell == .fish {
            // fish loads a function of that name from a file of that name.
            let functions = fishDirectory(s) + "/functions"
            if files.names(inDirectory: functions).contains("duckdb.fish") {
                definition = ShellDefinition(kind: .function, file: functions + "/duckdb.fish")
            }
        }

        let own = Set([directory + "/duckdb", normalized(s.bundlePath) + "/Contents/Helpers/duckdb"].flatMap { [$0, files.canonical($0)] })
        func isOwn(_ path: String) -> Bool { own.contains(path) || own.contains(files.canonical(path)) }
        var isFirst = false
        var other: String?
        for entry in s.loginPath ?? [] where entry.hasPrefix("/") {
            let candidate = normalized(entry) + "/duckdb"
            guard files.isExecutableFile(atPath: candidate) else { continue }
            if isOwn(candidate) { isFirst = true } else { other = candidate }
            break
        }
        if !isFirst, other == nil {
            other = (usualPlaces ?? Self.usualPlaces(homeDirectory: s.homeDirectory)).map { $0 + "/duckdb" }.first { files.isExecutableFile(atPath: $0) && !isOwn($0) }
        }
        return .found(Found(shell: shell, file: file, directory: directory, block: block, definition: definition,
                            isFirstOnLoginPath: isFirst, other: other))
    }

    // MARK: what is done

    public enum Action: Equatable, Sendable {
        /// `settled`: duckdb is this app's (or the block is the person's to mend); it need
        /// not be looked into again while the app stays where it is.
        case nothing(settled: Bool)
        /// The block is rewritten where it is, for where the app is now. Not asked: the
        /// block is the app's own, and it was agreed to once.
        case update
        /// No duckdb anywhere: the block is added. Not asked: nothing is taken from anybody.
        case add
        /// Another duckdb is what runs today; putting the app's in front changes what
        /// `duckdb` means in the person's shell.
        case ask(other: String)
    }

    /// What the app does by itself after a launch. (The Settings window shows the same
    /// finding and lets the person add the block whatever this says.)
    public static func action(for found: Found) -> Action {
        switch found.block {
        case .here, .damaged: return .nothing(settled: true)
        case .elsewhere: return .update
        case .none: break
        }
        // An alias or a function: a PATH entry would change nothing about what `duckdb`
        // runs, and asking would promise something that does not happen. The app stays out,
        // and looks again at the next launch.
        if found.definition != nil { return .nothing(settled: false) }
        if found.isFirstOnLoginPath { return .nothing(settled: true) }
        if let other = found.other { return .ask(other: other) }
        return .add
    }

    // MARK: the person's own duckdb in a startup file

    /// The startup files of that shell, read as text for an alias or a function `duckdb`.
    static func filesTheShellReads(_ shell: ShellPath.Shell, _ s: Surroundings) -> [String] {
        let home = normalized(s.homeDirectory)
        switch shell {
        case .zsh:
            let base = (s.zdotdir?.hasPrefix("/") ?? false) ? normalized(s.zdotdir!) : home
            var list = [".zshenv", ".zprofile", ".zshrc", ".zlogin"].map { base + "/" + $0 }
            if base != home { list.insert(home + "/.zshenv", at: 0) }
            return list
        case .bash:
            return [".bash_profile", ".bash_login", ".profile", ".bashrc"].map { home + "/" + $0 }
        case .fish:
            let fish = fishDirectory(s)
            return [fish + "/config.fish"]
        }
    }

    static func fishDirectory(_ s: Surroundings) -> String {
        ((s.xdgConfigHome?.hasPrefix("/") ?? false) ? normalized(s.xdgConfigHome!) : normalized(s.homeDirectory) + "/.config") + "/fish"
    }

    /// An `alias duckdb=...` or a function named duckdb in the text of a startup file. Read
    /// line by line as text; nothing is run, so a line inside a here-document or a
    /// condition counts like any other.
    public static func definitionOfDuckDB(in text: String, shell: ShellPath.Shell) -> ShellDefinition.Kind? {
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" || $0 == ";" }) {
            let words = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let first = words.first, !first.hasPrefix("#") else { continue }
            if first == "alias" {
                let names = words.dropFirst().drop { $0.hasPrefix("-") }
                if names.contains(where: { $0.hasPrefix("duckdb=") }) { return .alias }
                if shell == .fish, names.first == "duckdb" { return .alias }        // fish: alias duckdb 'something'
            }
            if first == "function", let name = words.dropFirst().first {
                if name == "duckdb" || name.hasPrefix("duckdb(") || name.hasPrefix("duckdb{") { return .function }
            }
            if shell != .fish {
                // duckdb() { ... }   duckdb () { ... }
                if first.hasPrefix("duckdb()") || (first == "duckdb" && words.dropFirst().first?.hasPrefix("()") == true) { return .function }
            }
        }
        return nil
    }

    private static func normalized(_ directory: String) -> String {
        var d = (directory as NSString).standardizingPath
        while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
        return d
    }
}

// MARK: - when

/// The PATH is looked into once per launch, after the first window has been up for a
/// moment and the login shell's environment is there (both, in whichever order), never
/// before the window; the question, when there is one, needs a window to be asked on.
/// A window that was closed meanwhile, or an app that is on its way out, ends it: nothing
/// is asked and nothing is noted, and the next launch looks again.
public struct PathCheckSequence: Equatable, Sendable {
    public enum Stage: Equatable, Sendable { case waiting, looking, asking, over }
    public private(set) var stage: Stage = .waiting
    private var windowHasBeenUp = false
    private var environmentIsThere = false
    private var postponed = 0

    /// How long the first window is up before anything is looked at.
    public static let delayAfterTheFirstWindow: TimeInterval = 1
    /// The question waits for a window without a sheet of its own this often, a second apart.
    public static let timesToLookForAWindow = 60

    public init() {}

    /// The first window has been up for `delayAfterTheFirstWindow`. True: look now.
    public mutating func theFirstWindowHasBeenUp(openWindows: Int) -> Bool {
        guard stage == .waiting else { return false }
        guard openWindows > 0 else { stage = .over; return false }
        windowHasBeenUp = true
        return begin()
    }

    /// The login shell's environment has arrived (or was given up on). True: look now.
    public mutating func theEnvironmentIsThere() -> Bool {
        guard stage == .waiting else { return false }
        environmentIsThere = true
        return begin()
    }

    private mutating func begin() -> Bool {
        guard windowHasBeenUp, environmentIsThere else { return false }
        stage = .looking
        return true
    }

    public enum Next: Equatable, Sendable {
        case nothing
        /// Note that duckdb is this app's.
        case noteSettled
        /// Write the block (add it, or rewrite it in place), without a question.
        case write
        /// Ask on a window, now.
        case ask(other: String)
        /// No window is free for a question (the one in front has a sheet up): call
        /// `looked` again in a second.
        case askLater
    }

    /// The look is over. `windowIsFree`: one of the app's DuckDB windows has no sheet on it.
    public mutating func looked(_ action: PathCheck.Action, openWindows: Int, windowIsFree: Bool) -> Next {
        guard stage == .looking else { return .nothing }
        switch action {
        case .nothing(let settled):
            stage = .over
            return settled ? .noteSettled : .nothing
        case .update, .add:
            // Also when the window has gone meanwhile: it is one small file, and nobody is asked.
            stage = .over
            return .write
        case .ask(let other):
            guard openWindows > 0 else { stage = .over; return .nothing }
            guard windowIsFree else {
                postponed += 1
                if postponed >= Self.timesToLookForAWindow { stage = .over; return .nothing }
                return .askLater
            }
            stage = .asking
            return .ask(other: other)
        }
    }

    /// The question has been answered, or went away with its window.
    public mutating func answered() {
        stage = .over
    }
}

// MARK: - the question

/// "Add duckdb to your shell PATH?", asked on a window in which the person may be typing.
public enum PathQuestion {
    public enum Answer: Equatable, Sendable {
        case add
        case notNow(doNotAskAgain: Bool)
        /// The window was closed, or the app quit, with the question on it.
        case unanswered
    }

    public enum Record: Equatable, Sendable {
        case nothing
        /// Never asked again.
        case suppressed
        /// Not asked again until the app's version has changed.
        case declined
    }

    public static func record(after answer: Answer) -> Record {
        switch answer {
        case .add, .unanswered: return .nothing
        case .notNow(let never): return never ? .suppressed : .declined
        }
    }

    public static let add = "Add to PATH"
    public static let notNow = "Not Now"
    public static let doNotAskAgain = "Do not ask again"

    /// The keys of the two buttons. "Add to PATH" has none: the question appears while the
    /// person may be typing a statement, and a Return meant for DuckDB must not change a
    /// startup file. "Not Now" is Escape, which nobody types into DuckDB by the way.
    public static let addKey = ""
    public static let notNowKey = "\u{1b}"

    /// For this long after the question has appeared its buttons take nothing, neither a
    /// key nor a click: what was on its way to the terminal when the sheet came down
    /// (a Space, an Escape, a click where a button now is) answers nothing.
    public static let holdOff: TimeInterval = 1.5

    public static func takesAnswers(shownFor seconds: TimeInterval) -> Bool {
        seconds >= holdOff
    }
}
