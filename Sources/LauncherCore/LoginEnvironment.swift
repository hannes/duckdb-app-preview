// The environment `duckdb` runs in. The app is started by the Finder or the Dock, with the
// bare environment of the login session: a PATH without Homebrew, no LANG. DuckDB starts other
// programs (`.shell`, an editor, a pager), so it should have what a shell in a terminal
// window has. The user's login shell is asked for it, once per run of the app:
//
//     <login shell> -l -c 'exec "$@"' <shell> <the app's executable> --print-environment
//
// A login shell that is not interactive: zsh reads .zshenv, .zprofile and .zlogin, bash reads
// .bash_profile (or .bash_login, .profile), fish reads its configuration. It does not read
// .zshrc or .bashrc, where prompts, themes and "would you like to update?" questions live.
// It has nothing to read from and no terminal. The program it becomes prints its environment
// between two markers, so that anything a startup file prints itself is left out.
//
// Nothing waits for the shell. A window that opens before the answer is there starts its
// DuckDB with a plain environment (`session` with `captured: nil`), and so does every
// window when the shell is not one of the known ones, does not start, does not answer in
// time or answers nonsense. It is not known how broken a login shell's configuration
// is: DuckDB must start on time whatever a startup file does.
import Foundation

public enum LoginEnvironment {
    static let beginMarker = "__DUCKDB_APP_ENVIRONMENT_BEGIN__"
    static let endMarker = "__DUCKDB_APP_ENVIRONMENT_END__"

    /// What `--print-environment` writes: the markers and, between them, NAME=value entries,
    /// each of them (and each marker) followed by a NUL byte. Values may contain newlines.
    public static func dump(_ environment: [String: String]) -> Data {
        var data = Data()
        func add(_ text: String) { data.append(contentsOf: Array(text.utf8)); data.append(0) }
        add(beginMarker)
        for (name, value) in environment.sorted(by: { $0.key < $1.key }) where !name.isEmpty && !name.contains("=") {
            add("\(name)=\(value)")
        }
        add(endMarker)
        return data
    }

    /// The environment in `output`, nil when it is not there in full (the shell failed or was
    /// cut short) or has no PATH (then it is not an environment worth having).
    public static func parse(_ output: Data) -> [String: String]? {
        let begin = Data(beginMarker.utf8) + [0]
        let end = Data(endMarker.utf8) + [0]
        guard let beginRange = output.range(of: begin, options: .backwards),
              let endRange = output.range(of: end, in: beginRange.upperBound..<output.endIndex) else { return nil }
        var environment: [String: String] = [:]
        for entry in output[beginRange.upperBound..<endRange.lowerBound].split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { continue }
            environment[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        guard let path = environment["PATH"], !path.isEmpty else { return nil }
        return environment
    }

    /// In what `capture` returns from zsh: the shell's ZDOTDIR, exported or not; empty when
    /// it has none. (`session` leaves it out, like every name that begins with DUCKDB_APP_.)
    public static let zdotdirVariable = "DUCKDB_APP_ZDOTDIR"

    /// The arguments with which the login shell runs `command` (a program and its arguments)
    /// in the environment a login gives; nil for a shell that is not known here (tcsh, nu, ...).
    public static func shellArguments(shellPath: String, command: [String]) -> [String]? {
        let name = (shellPath as NSString).lastPathComponent
        switch name {
        case "zsh":
            // zsh's ZDOTDIR (where its .zshrc is) is often set in ~/.zshenv without being
            // exported; the shell says what it is, under a name of the app's.
            return ["-l", "-c", "\(zdotdirVariable)=\"${ZDOTDIR-}\" exec \"$@\"", name] + command
        case "bash", "sh", "dash", "ksh":
            return ["-l", "-c", "exec \"$@\"", name] + command
        case "fish":
            // fish has no "$@" for -c; the words are quoted its way (\\ and \' inside '...').
            let quoted = command.map { "'" + $0.replacingOccurrences(of: "\\", with: "\\\\", options: .literal).replacingOccurrences(of: "'", with: "\\'", options: .literal) + "'" }
            return ["-l", "-c", "exec " + quoted.joined(separator: " ")]
        default:
            return nil
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case unknownShell(String)
        case didNotStart(String)
        case timedOut
        case noAnswer
    }

    /// What the shell is told so that the usual frameworks stay quiet in a run nobody is
    /// looking at: oh-my-zsh does not look for an update of itself (and does not ask), does
    /// not complain about the permissions of completion folders; and the terminal is one
    /// nobody would draw a prompt or a banner for. They are the shell's only: `capture`
    /// takes them out of what it returns, unless a startup file set them to something else.
    public static let quietVariables = [
        "DISABLE_AUTO_UPDATE": "true", "DISABLE_UPDATE_PROMPT": "true", "ZSH_DISABLE_COMPFIX": "true", "TERM": "dumb",
    ]

    /// Runs the login shell and returns the environment it ends up with. Blocks for at most
    /// `timeout` seconds; call it off the main thread (nothing in the app waits for it: a
    /// window that opens before the answer is there starts without it).
    ///
    /// The shell cannot ask anybody anything, and nothing of it stays behind: it reads from
    /// /dev/null, it is the leader of a session of its own and so has no terminal (opening
    /// /dev/tty fails), what it prints is read as it comes and only what is between the
    /// markers counts, and when the answer is there or the time is up the shell and
    /// everything in its process group are killed (SIGKILL), also what a startup file left
    /// running in the background. Only what detached itself into a session of its own
    /// (an agent, a daemon) stays.
    public static func capture(shellPath: String, command: [String], environment: [String: String], homeDirectory: String,
                               timeout: TimeInterval) -> Result<[String: String], Failure> {
        guard let arguments = shellArguments(shellPath: shellPath, command: command) else {
            return .failure(.unknownShell(shellPath))
        }
        let given = environment.merging(quietVariables) { _, quiet in quiet }
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { return .failure(.didNotStart(String(cString: strerror(errno)))) }
        let (readEnd, writeEnd) = (descriptors[0], descriptors[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, homeDirectory)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A session of its own (no terminal; its process group is its own, too), none of the
        // app's descriptors (the terminals of its windows), signals as a new program has them.
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        var argv: [UnsafeMutablePointer<CChar>?] = ([shellPath] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = given.filter { !$0.key.isEmpty && !$0.key.contains("=") }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }
        var pid: pid_t = 0
        // Not while a window's program is being started (PtyProcess: one start at a time;
        // the app may open its first window at this very moment).
        PtyProcess.spawnLock.lock()
        let spawned = posix_spawn(&pid, shellPath, &actions, &attributes, &argv, &envp)
        PtyProcess.spawnLock.unlock()
        close(writeEnd)
        guard spawned == 0 else {
            close(readEnd)
            return .failure(.didNotStart(String(cString: strerror(spawned))))
        }

        // Read until the end marker, the end of the output or the time limit. However much
        // a startup file prints before the markers, it is taken off the pipe as it comes.
        let end = Data(endMarker.utf8) + [0]
        var collected = Data()
        var answered = false
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout) * 1_000_000_000)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        reading: while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            var waitFor = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waitFor, 1, Int32(min(UInt64(Int32.max), (deadline - now) / 1_000_000 + 1)))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { if ready == 0 { continue } else { break } }
            let count = read(readEnd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { answered = true; break }            // the output is over
            // (The marker is looked for in what is new, and a little before it.)
            let from = max(collected.startIndex, collected.endIndex - end.count)
            collected.append(contentsOf: buffer[0..<count])
            if collected.range(of: end, in: from..<collected.endIndex) != nil { answered = true; break reading }
        }
        close(readEnd)
        // The whole group, then the shell by its own number (should it not have become a
        // group). It is collected only after that: until then its number is nobody else's.
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}

        guard var parsed = parse(collected), !(parsed["HOME"] ?? "").isEmpty else {
            return .failure(answered ? .noAnswer : .timedOut)
        }
        for (name, quiet) in quietVariables where parsed[name] == quiet { parsed[name] = environment[name] }
        return .success(parsed)
    }

    /// The directories a login adds on a Mac with Homebrew, then the system's: used when the
    /// login shell could not be asked.
    public static let fallbackPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    public struct Account: Equatable, Sendable {
        public var homeDirectory: String
        public var userName: String
        public var shellPath: String
        public init(homeDirectory: String, userName: String, shellPath: String) {
            self.homeDirectory = homeDirectory
            self.userName = userName
            self.shellPath = shellPath
        }
    }

    /// The environment for a program in one of the app's windows.
    ///
    /// - Parameters:
    ///   - captured: what the login shell reported; nil when it could not be asked. Then
    ///     `inherited` (the app's own environment) is the base, with `fallbackPath`.
    ///   - localeIdentifier: the locale to name in LANG when nothing sets one, e.g.
    ///     "en_US.UTF-8"; nil when the system has no such locale. Without any, programs take
    ///     the terminal for ASCII only; then LC_CTYPE=UTF-8 is set, as Terminal does.
    public static func session(captured: [String: String]?, inherited: [String: String], account: Account,
                               localeIdentifier: String?, appVersion: String) -> [String: String] {
        var environment = captured ?? inherited
        // The switches of the app's own tests are not for the programs it runs.
        for name in environment.keys where name.hasPrefix("DUCKDB_APP_") && name != "DUCKDB_APP_NO_UPDATE_CHECK" {
            environment[name] = nil
        }
        for name in ["OLDPWD", "_", "TERM_SESSION_ID", "TERMCAP", "COLUMNS", "LINES"] { environment[name] = nil }
        if captured == nil || (environment["PATH"] ?? "").isEmpty { environment["PATH"] = fallbackPath }
        environment["HOME"] = account.homeDirectory
        environment["PWD"] = account.homeDirectory
        for (name, value) in ["USER": account.userName, "LOGNAME": account.userName, "SHELL": account.shellPath]
        where (environment[name] ?? "").isEmpty {
            environment[name] = value
        }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = AppIdentity.name
        environment["TERM_PROGRAM_VERSION"] = appVersion
        let hasLocale = ["LC_ALL", "LC_CTYPE", "LANG"].contains { !(environment[$0] ?? "").isEmpty }
        if !hasLocale {
            if let localeIdentifier {
                environment["LANG"] = localeIdentifier
            } else {
                environment["LC_CTYPE"] = "UTF-8"
            }
        }
        return environment
    }

    /// "en_US.UTF-8" for language "en" and region "US" if the system has that locale.
    public static func localeIdentifier(languageCode: String?, regionCode: String?, localesDirectory: String = "/usr/share/locale") -> String? {
        guard let languageCode, let regionCode else { return nil }
        let identifier = "\(languageCode)_\(regionCode).UTF-8"
        guard identifier.allSatisfy({ $0.isLetter || $0.isNumber || "_.-".contains($0) }) else { return nil }
        return FileManager.default.fileExists(atPath: localesDirectory + "/" + identifier) ? identifier : nil
    }
}

/// What the app's windows are started with, for one run of the app: found once, off the
/// thread that asks for it, and kept. The work begins when this is made, which the app
/// does first of all, before there is an application object or a window: the login shell
/// takes a moment (20 to 30 ms on the Mac this was measured on, more with slow startup
/// files, and for ever with broken ones), and that moment is usually over when the first
/// window is made. A window never waits: it takes `ifReady`, and starts without when
/// there is nothing yet. `whenReady` is for what can wait (the look at the PATH).
public final class EnvironmentRequest<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var waiting: [(Value) -> Void] = []
    private let callbackQueue: DispatchQueue

    /// - Parameters:
    ///   - callbackQueue: where those are told who asked before the answer was known.
    ///   - find: finds it; may take its time (it runs on a background queue).
    public init(callbackQueue: DispatchQueue = .main, find: @escaping @Sendable () -> Value) {
        self.callbackQueue = callbackQueue
        DispatchQueue.global(qos: .userInitiated).async {
            let found = find()
            self.lock.lock()
            self.value = found
            let waiting = self.waiting
            self.waiting = []
            self.lock.unlock()
            if !waiting.isEmpty {
                self.callbackQueue.async { for use in waiting { use(found) } }
            }
        }
    }

    /// Calls `use` with the answer: before this returns if it is known, else on the
    /// callback queue as soon as it is (in the order asked).
    public func whenReady(_ use: @escaping (Value) -> Void) {
        lock.lock()
        if let value {
            lock.unlock()
            use(value)
        } else {
            waiting.append(use)
            lock.unlock()
        }
    }

    /// The answer, if it is known by now.
    public var ifReady: Value? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Which environment a window's DuckDB is started with, and what the window says about it.
public enum SessionStart {
    public enum Source: Equatable, Sendable {
        /// What the login shell gave.
        case shell
        /// The shell has not answered yet: the plain environment, now. Later windows and
        /// tabs get the shell's once it is there.
        case shellNotYet
        /// The shell was given up on (it failed, hung, answered nonsense): the plain
        /// environment, for this run of the app.
        case shellFailed
    }

    /// What the login shell made of the request: `environment` is nil when it was given up on.
    public struct Answer: Sendable {
        public var environment: [String: String]?
        /// zsh's ZDOTDIR as the shell has it (LoginEnvironment.zdotdirVariable); nil when none.
        public var zdotdir: String?
        public init(environment: [String: String]?, zdotdir: String? = nil) {
            self.environment = environment
            self.zdotdir = (zdotdir ?? "").isEmpty ? nil : zdotdir
        }
    }

    /// The environment for a window that opens now, and where it is from. Never waits.
    /// - Parameters:
    ///   - answer: the shell's answer if it is there (EnvironmentRequest.ifReady).
    ///   - plain: the environment without the shell (LoginEnvironment.session with `captured: nil`).
    public static func environment(answer: Answer?, plain: @autoclosure () -> [String: String]) -> (environment: [String: String], source: Source) {
        guard let answer else { return (plain(), .shellNotYet) }
        if let environment = answer.environment { return (environment, .shell) }
        return (plain(), .shellFailed)
    }

    /// The line a window shows for a while (its subtitle) when its DuckDB was started without
    /// the shell's environment; nil when all is as it should be. The app shows it once per
    /// run, on the first window it applies to.
    public static func note(for source: Source) -> String? {
        switch source {
        case .shell: return nil
        case .shellNotYet: return "Started without your shell environment (the login shell had not answered yet). New tabs will have it."
        case .shellFailed: return "Started without your shell environment (the login shell did not give one)."
        }
    }
}
