// Why the app went away, in the app's own words, on disk before it goes:
// ~/Library/Application Support/DuckDB/Logs/quit.log (the last few hundred lines are kept).
//
// An app can go without a crash report: a signal that makes none (SIGPIPE, SIGTERM, SIGHUP,
// SIGINT, ...), an exit() from somewhere, a terminate: of its own. A report of "it crashed
// while I switched modes" then leaves nothing to read. So:
//
// - SIGPIPE is ignored for the whole life of the app (a write to something whose other side
//   is gone is an error the writer gets, EPIPE, and not the end of the app). The command
//   line client in a terminal gets its signals back as any program has them (CPty).
// - Every way out writes a line first: a terminate: the app calls itself (why, and from
//   where), the question whether it may quit (who asks: the person, the system, an update),
//   the quit itself, an exit(), and a signal that ends the app, with the process that sent
//   it (written from the signal's handler with nothing but write(2) to a file that is open
//   since the launch; then the signal is let through as it would have been).
// - A launch writes a line too, so that a run without an end in the log is one that was
//   killed outright (SIGKILL, a power cut), which nothing can write about.
import AppKit
import LauncherCore

nonisolated(unsafe) private var quitLogDescriptor: Int32 = -1
nonisolated(unsafe) private var quitLogSaidGoodbye = false
private let quitLogLineSize = 160
nonisolated(unsafe) private let quitLogLine = UnsafeMutablePointer<UInt8>.allocate(capacity: quitLogLineSize)

enum QuitLog {
    static let signals: [Int32] = [SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGALRM, SIGXCPU, SIGXFSZ, SIGVTALRM, SIGPROF, SIGUSR1, SIGUSR2]

    static var file: URL {
        URL(fileURLWithPath: Surroundings.home, isDirectory: true).appendingPathComponent("Library/Application Support/DuckDB/Logs/quit.log")
    }

    /// At the very start of an ordinary run (not of the harnesses, which have a caller that sees how they end).
    static func begin() {
        signal(SIGPIPE, SIG_IGN)
        let file = file
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not without end: the older half goes when the file has grown.
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 256 << 10,
           let text = try? String(contentsOf: file, encoding: .utf8) {
            try? Data(text.suffix(96 << 10).drop { $0 != "\n" }.dropFirst().utf8).write(to: file)
        }
        quitLogDescriptor = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        let version = AppIdentity.versionAndBuild(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                                                  build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        note("launched: version \(version), pid \(getpid()), parent \(getppid())")
        for number in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { number, info, _ in
                // Only what a signal handler may do: no memory is asked for, the line is put into a buffer
                // that is there since the launch, and written with write(2).
                let line = quitLogLine
                var count = 0
                func put(_ text: StaticString) {
                    var index = 0
                    while index < text.utf8CodeUnitCount, count < quitLogLineSize { line[count] = text.utf8Start[index]; count += 1; index += 1 }
                }
                func put(_ value: Int32) {
                    var rest = value < 0 ? 0 : Int(value), divisor = 1
                    while rest / divisor >= 10 { divisor *= 10 }
                    while divisor > 0, count < quitLogLineSize { line[count] = UInt8(48 + rest / divisor); count += 1; rest %= divisor; divisor /= 10 }
                }
                put("signal "); put(number); put(" from pid "); put(info?.pointee.si_pid ?? 0); put(": the app ends without a quit (pid "); put(getpid()); put(")\n")
                if quitLogDescriptor >= 0 { _ = write(quitLogDescriptor, line, count) }
                quitLogSaidGoodbye = true
                signal(number, SIG_DFL)
                kill(getpid(), number)
            }
            action.sa_flags = SA_SIGINFO
            sigemptyset(&action.sa_mask)
            sigaction(number, &action, nil)
        }
        atexit {
            guard !quitLogSaidGoodbye else { return }
            QuitLog.note("exit() without a quit, from: " + QuitLog.caller(skipping: 1))
        }
    }

    /// One line, on disk when this returns.
    static func note(_ what: String) {
        guard quitLogDescriptor >= 0 else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = Array("\(stamp) \(what.replacingOccurrences(of: "\n", with: " | "))\n".utf8)
        _ = line.withUnsafeBytes { write(quitLogDescriptor, $0.baseAddress, $0.count) }
        fsync(quitLogDescriptor)
    }

    /// The app is about to call terminate: itself. `why` in plain words; where from is added.
    static func terminating(_ why: String) {
        note("terminate: called by the app: \(why); from: " + caller(skipping: 2))
    }

    /// The quit is under way in good order (applicationWillTerminate): what follows is the exit that belongs to it.
    static func quitting(_ why: String) {
        note("quitting: \(why)")
        quitLogSaidGoodbye = true
    }

    /// The frames of this app above the one that asks, innermost first, without addresses.
    static func caller(skipping: Int) -> String {
        Thread.callStackSymbols.dropFirst(skipping + 1).prefix(10).map { symbol in
            let parts = symbol.split(separator: " ", omittingEmptySubsequences: true)
            return parts.count > 3 ? parts[1] + " " + parts[3...].joined(separator: " ") : symbol
        }.joined(separator: " < ")
    }
}
