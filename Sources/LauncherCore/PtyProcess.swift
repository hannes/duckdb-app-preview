// A program running on a pseudo-terminal of its own: what is behind each window of the app.
// No AppKit and no terminal emulation here (that is SwiftTerm, in the app); this is the part
// that can be tested without a screen: starting the program, its output, its input, the window
// size, and its end.
import CPty
import Darwin
import Foundation

public final class PtyProcess: @unchecked Sendable {
    public struct Size: Equatable, Sendable {
        public var columns: Int
        public var rows: Int
        public var pixelWidth: Int
        public var pixelHeight: Int
        public init(columns: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
            self.columns = columns
            self.rows = rows
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }
        var winsize: Darwin.winsize {
            func clamp(_ value: Int) -> UInt16 { UInt16(max(0, min(value, Int(UInt16.max)))) }
            return Darwin.winsize(ws_row: clamp(rows), ws_col: clamp(columns), ws_xpixel: clamp(pixelWidth), ws_ypixel: clamp(pixelHeight))
        }
    }

    /// How the program ended.
    public enum Ending: Equatable, Sendable {
        case exited(Int32)
        case signaled(Int32)

        /// From the status waitpid(2) reports.
        public init(waitStatus status: Int32) {
            let signal = status & 0x7f
            self = signal == 0 ? .exited((status >> 8) & 0xff) : .signaled(signal)
        }
    }

    public struct StartError: Error, LocalizedError, Equatable {
        /// What was being done ("starting /path/duckdb").
        public let action: String
        public let code: Int32
        public var errorDescription: String? { "\(action): \(String(cString: strerror(code)))" }
    }

    /// The file descriptor of the terminal's controlling side. Closed when the last user of it
    /// is gone (the reader, a write in progress, the process object), never under one of them.
    private final class Descriptor: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    public let pid: pid_t
    private let terminal: Descriptor
    private let ioQueue = DispatchQueue(label: "org.duckdb.DuckDB.pty")
    private let writeQueue = DispatchQueue(label: "org.duckdb.DuckDB.pty.write")
    private let callbackQueue: DispatchQueue
    private let onOutput: ([UInt8]) -> Void
    private let onEnd: (Ending) -> Void
    /// (Written once, by the thread that starts the program, before the source is resumed; read on ioQueue.
    /// Under the lock all the same: that the one comes before the other, a tool that looks for races cannot know.)
    private var readSource: DispatchSourceRead?
    private var source: DispatchSourceRead? { lock.withLock { readSource } }
    // Only on ioQueue:
    private var ending: Ending?
    private var outputIsOver = false
    private var reported = false
    /// (Also taken by LoginEnvironment.capture while it starts the login shell.)
    static let spawnLock = NSLock()
    // Under the lock:
    private let lock = NSLock()
    private var running = true
    /// What was handed to `write` and is neither written nor given up yet, in pieces.
    private var waitingWrites = 0
    /// How often the terminal was given a piece to take (for the tests: one that it does not take is given once).
    private var writeCalls = 0
    var piecesGiven: Int { lock.withLock { writeCalls } }
    /// Counts up when what waits to be written is given up (an interrupt went past it).
    private var givenUp = 0

    /// Starts `executable` as the process of a new pseudo-terminal: a session of its own with
    /// that terminal as its controlling terminal (so that Ctrl-C and a changed window size reach
    /// it as signals), standard input, output and error on it, nothing else inherited.
    /// Throws when the program cannot be started (it does not exist, is not executable, ...).
    ///
    /// - Parameters:
    ///   - arguments: without the program's own name.
    ///   - onOutput: what the program wrote, in order, on `callbackQueue`. The next piece is
    ///     read only when this has returned, so a program that prints faster than the window
    ///     draws is slowed down instead of filling memory.
    ///   - onEnd: once, on `callbackQueue`, after the last output.
    public init(executable: String, arguments: [String] = [], environment: [String: String], currentDirectory: String?,
                size: Size, callbackQueue: DispatchQueue = .main,
                onOutput: @escaping ([UInt8]) -> Void, onEnd: @escaping (Ending) -> Void) throws {
        self.callbackQueue = callbackQueue
        self.onOutput = onOutput
        self.onEnd = onEnd

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        // In C (Sources/CPty): forkpty, and between fork and exec nothing but system calls.
        var child: pid_t = 0
        var primary: Int32 = -1
        var failedStep: Int32 = 0
        let windowSize = size.winsize
        // One at a time: forkpty is not safe to call from several threads at once on macOS
        // (seen on macOS 26: it fails with errno -6, and now and then a program started that
        // way was never heard of again), and a program started by another thread meanwhile
        // would inherit this one's descriptors for a moment. The app starts its programs on
        // the main thread; the tests do not.
        Self.spawnLock.lock()
        let code = duckdb_pty_spawn(executable, &argv, &envp, currentDirectory, windowSize.ws_col, windowSize.ws_row,
                                    windowSize.ws_xpixel, windowSize.ws_ypixel, &child, &primary, &failedStep)
        Self.spawnLock.unlock()
        guard code == 0 else {
            let action: String
            switch failedStep {
            case DUCKDB_PTY_STEP_DIRECTORY: action = "changing to \(currentDirectory ?? "the directory")"
            case DUCKDB_PTY_STEP_EXECUTE: action = "starting \(executable)"
            default: action = "opening a pseudo-terminal"
            }
            throw StartError(action: action, code: code)
        }
        pid = child
        terminal = Descriptor(primary)

        let terminal = self.terminal
        let reader = DispatchSource.makeReadSource(fileDescriptor: primary, queue: ioQueue)
        reader.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let count = Darwin.read(terminal.fd, &buffer, buffer.count)
            guard let self else { return }
            if count > 0 {
                buffer.removeSubrange(count...)
                self.callbackQueue.sync { self.onOutput(buffer) }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                // The last program holding the terminal has closed it.
                self.outputIsOver = true
                self.source?.cancel()
                self.reportEndIfComplete()
            }
        }
        reader.setCancelHandler { _ = terminal }       // keeps the descriptor open until the source is done with it
        lock.withLock { readSource = reader }

        let watcher = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: ioQueue)
        watcher.setEventHandler { [weak self] in
            // The program is collected whether or not anybody still wants to know how it
            // ended: a window that was closed has let go of this object, and a program that
            // nobody waits for stays behind as a zombie for as long as the app runs. (The
            // source keeps itself until then: its handler holds it, and is released when
            // the source is cancelled.)
            var status: Int32 = 0
            var waited: pid_t
            // Under the lock, with `running`: no signal is sent to a process id that has
            // been collected (and may by now be somebody else's).
            self?.lock.lock()
            repeat { waited = waitpid(child, &status, 0) } while waited < 0 && errno == EINTR
            self?.running = false
            self?.lock.unlock()
            watcher.cancel()
            guard let self, self.ending == nil else { return }
            self.ending = waited == child ? Ending(waitStatus: status) : .exited(0)
            // What the program printed last is usually read by now. If something it started
            // still holds the terminal open, the end is reported all the same, a moment later.
            self.ioQueue.asyncAfter(deadline: .now() + 0.25) {
                self.outputIsOver = true
                self.reportEndIfComplete()
            }
            self.reportEndIfComplete()
        }
        reader.resume()
        watcher.resume()
    }

    private func reportEndIfComplete() {
        guard let ending, outputIsOver, !reported else { return }
        reported = true
        source?.cancel()
        callbackQueue.async { self.onEnd(ending) }
    }

    /// The program has not ended yet.
    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// The program reads its keys one by one (a line editor at its prompt), not lines that the terminal collects for
    /// it: what the terminal is set to at this moment. A program that is busy with something else has usually given
    /// the terminal back.
    public var readsKeysItself: Bool {
        guard isRunning else { return false }
        var settings = termios()
        return tcgetattr(terminal.fd, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON) == 0
    }

    /// What Clear does: what the window's terminal is fed, and what is typed to the program.
    /// At a line editor's prompt the lines above go and the program is asked to draw its prompt again (Ctrl-L, which
    /// it answers by clearing the screen). A program that is busy reads no key: Ctrl-L would wait, and clear the
    /// screen when the program is next at its prompt, with what it had printed by then. The screen is cleared here
    /// instead, and nothing is typed.
    public static func clear(isRunning: Bool, readsKeysItself: Bool) -> (fed: String, typed: [UInt8]) {
        if isRunning, readsKeysItself { return ("\u{1b}[3J", [0x0c]) }
        return ("\u{1b}[3J\u{1b}[2J\u{1b}[H", [])
    }

    /// What was typed (or pasted): written to the program in order, without blocking the caller.
    public func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if bytes == [0x03], interruptPastWhatWaits() { return }
        let terminal = self.terminal
        let round: Int = lock.withLock { waitingWrites += 1; return givenUp }
        writeQueue.async { [weak self] in
            defer { self?.lock.withLock { self?.waitingWrites -= 1 } }
            var offset = 0
            while offset < bytes.count {
                guard let self, self.isRunning else { return }
                if self.lock.withLock({ self.givenUp }) != round {
                    // (What of it the terminal took after the interrupt had emptied it, at most one piece.)
                    var input = FREAD
                    _ = ioctl(terminal.fd, TIOCFLUSH, &input)
                    return
                }
                // In pieces: a program that reads nothing lets the terminal fill, and the rest waits here, where it can be given up.
                let end = min(bytes.count, offset + PtyProcess.writePiece)
                self.lock.withLock { self.writeCalls += 1 }
                let written = bytes[offset..<end].withUnsafeBytes { Darwin.write(terminal.fd, $0.baseAddress, $0.count) }
                if written > 0 {
                    offset += written
                } else if errno != EINTR && errno != EAGAIN {
                    return
                }
            }
        }
    }
    static let writePiece = 256

    /// Ctrl-C while something waits to be written: a program that handles keys itself reads them, and nothing waits
    /// for long. One that leaves interrupts to the terminal is busy and reads nothing; the key would wait behind
    /// everything that was pasted. The terminal is told to interrupt, as it does itself when it reads the key: what
    /// was typed ahead is dropped, and the program gets the signal. `false`: not the case, the key goes its way.
    private func interruptPastWhatWaits() -> Bool {
        guard lock.withLock({ running && waitingWrites > 0 }) else { return false }
        var settings = termios()
        guard tcgetattr(terminal.fd, &settings) == 0, settings.c_lflag & tcflag_t(ISIG) != 0, settings.c_cc.8 == 0x03 else { return false }      // (c_cc[VINTR])
        lock.withLock { givenUp += 1 }
        // TIOCSIG (sys/ttycom.h, _IO('t', 95)): the terminal empties its queues and signals the program in front.
        return ioctl(terminal.fd, 0x2000_745f, SIGINT) == 0
    }

    /// The window has a new size: the terminal is told, and the program gets SIGWINCH.
    public func resize(to size: Size) {
        guard isRunning else { return }
        var windowSize = size.winsize
        _ = ioctl(terminal.fd, TIOCSWINSZ, &windowSize)
    }

    /// The window is going away: the program is told so as a terminal does (SIGHUP, to the
    /// whole session's process group), and killed if it is still there after `grace` seconds.
    public func hangUp(killAfter grace: TimeInterval = 2) {
        guard isRunning else { return }
        signalGroup(SIGHUP)
        signalGroup(SIGCONT)
        ioQueue.asyncAfter(deadline: .now() + grace) {
            self.signalGroup(SIGKILL)
        }
    }

    /// Only while the program has not been collected: afterwards its process id means nothing.
    private func signalGroup(_ signal: Int32) {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        // The program leads its own process group (it leads its session).
        if kill(-pid, signal) != 0 { _ = kill(pid, signal) }
    }

    deinit {
        // Not the watch for the program's end: that stays until the program has been collected.
        readSource?.cancel()
    }
}
