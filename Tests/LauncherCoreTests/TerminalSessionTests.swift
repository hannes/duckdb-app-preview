// What is behind a window of the app, without the window: a program on a pseudo-terminal
// (PtyProcess), the environment it gets (LoginEnvironment), and what its end means for the
// window (SessionEnd). The last suite runs the real DuckDB command line client, in place,
// from the build directory, with a home directory of its own.
import Foundation
import Testing
@testable import LauncherCore

/// A temporary directory that is removed when the test is over.
private final class Folder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    var path: String { Paths.canonical(url.path) }
    func write(_ text: String, to name: String, executable: Bool = false) throws -> String {
        let file = url.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        return file.path
    }
}

/// A program on a pseudo-terminal, with what it printed and how it ended.
private final class Session: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var end: PtyProcess.Ending?
    private(set) var process: PtyProcess!
    var answersQueries = true

    init(_ executable: String, _ arguments: [String] = [], environment: [String: String] = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
         directory: String? = nil, size: PtyProcess.Size = .init(columns: 120, rows: 36)) throws {
        process = try PtyProcess(
            executable: executable, arguments: arguments, environment: environment, currentDirectory: directory, size: size,
            callbackQueue: DispatchQueue(label: "test.callbacks"),
            onOutput: { [weak self] more in
                guard let self else { return }
                self.lock.lock(); self.bytes.append(contentsOf: more); self.lock.unlock()
                // DuckDB asks the terminal at start what its background colour is and what kind
                // of terminal it is (ESC ] 11 ; ? BEL, then ESC [ c), and waits five seconds for
                // an answer. A terminal answers; so does this stand-in, as a terminal that does
                // not tell its colours: the answer to the second question only.
                if self.answersQueries, String(decoding: more, as: UTF8.self).contains("\u{1b}[c") {
                    self.process?.write(Array("\u{1b}[?62;c".utf8))
                }
            },
            onEnd: { [weak self] ending in
                guard let self else { return }
                self.lock.lock(); self.end = ending; self.lock.unlock()
            })
    }

    convenience init(sh script: String, environment: [String: String] = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                     directory: String? = nil, size: PtyProcess.Size = .init(columns: 120, rows: 36)) throws {
        try self.init("/bin/sh", ["-c", script], environment: environment, directory: directory, size: size)
    }

    var output: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes, as: UTF8.self)
    }
    var ending: PtyProcess.Ending? {
        lock.lock(); defer { lock.unlock() }
        return end
    }
    /// How much has been printed so far: to look only at what comes after.
    var mark: Int {
        lock.lock(); defer { lock.unlock() }
        return bytes.count
    }
    func output(since mark: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes[min(mark, bytes.count)...], as: UTF8.self)
    }

    func type(_ text: String) { process.write(Array(text.utf8)) }

    /// Waits (up to `seconds`) until what was printed since `mark` contains `text`.
    @discardableResult
    func expect(_ text: String, since mark: Int = 0, within seconds: Double = 10) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if output(since: mark).contains(text) { return true }
            usleep(20_000)
        }
        return output(since: mark).contains(text)
    }

    func waitForEnd(within seconds: Double = 10) -> PtyProcess.Ending? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let ending { return ending }
            usleep(20_000)
        }
        return ending
    }
}

/// How many descriptors this process has open. The tests run side by side in one process,
/// and the others open and close terminals of their own all the time: so not one look, but
/// the fewest seen over a while (what is open for good stays in every look).
private func fewestOpenDescriptors(over seconds: Double = 0.5) -> Int {
    func now() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
    var fewest = now()
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        usleep(20_000)
        fewest = min(fewest, now())
    }
    return fewest
}

/// Waits (up to ten seconds) until no more than `limit` descriptors are open; what it saw last.
private func openDescriptorsSettled(atMost limit: Int) -> Int {
    var seen = fewestOpenDescriptors(over: 0.3)
    let deadline = Date().addingTimeInterval(10)
    while seen > limit && Date() < deadline { seen = fewestOpenDescriptors(over: 0.3) }
    return seen
}

/// The text without the escape sequences a terminal would act on (colours, cursor moves).
private func plain(_ text: String) -> String {
    var result = ""
    var iterator = text.unicodeScalars.makeIterator()
    while let scalar = iterator.next() {
        guard scalar == "\u{1b}" else { result.unicodeScalars.append(scalar); continue }
        guard let kind = iterator.next() else { break }
        if kind == "[" {
            while let next = iterator.next(), !(0x40...0x7e).contains(next.value) {}
        } else if kind == "]" {
            while let next = iterator.next(), next != "\u{07}", next != "\u{1b}" {}
        }
    }
    return result
}

// MARK: - the pseudo-terminal

@Suite struct AProgramOnAPseudoTerminal {
    @Test func itsOutputArrivesAndItsEndIsReportedAfterIt() throws {
        let session = try Session(sh: "printf 'one\\n'; sleep 0.2; printf 'two ┌─┐ ü\\n'")
        #expect(session.waitForEnd() == .exited(0))
        #expect(session.output == "one\r\ntwo ┌─┐ ü\r\n")           // the terminal turns \n into \r\n; UTF-8 as it is
        #expect(!session.process.isRunning)
    }

    @Test func itHasARealTerminalOnAllThree() throws {
        // (Not `tty`: it looks its terminal up by name in /dev, and while other programs open and close terminals
        // that look-up fails now and then, "not a tty" on a terminal: seen once in the whole suite, and in 22 of 9,000
        // plain forkpty starts with six processes doing the same. What the terminal itself answers does not.)
        let session = try Session(sh: "test -t 0 && test -t 1 && test -t 2 && echo all-three; stty size")
        #expect(session.waitForEnd() == .exited(0))
        let lines = session.output.components(separatedBy: "\r\n")
        #expect(lines.first == "all-three")
        #expect(lines.count > 1 && lines[1] == "36 120")
    }

    /// Not through a shell: a shell may take the terminal for itself, which would hide a
    /// program that was started without one. (An earlier version of PtyProcess used
    /// posix_spawn with a new session and the terminal opened as standard input. macOS does
    /// not make that the controlling terminal: /bin/cat and duckdb had none, Ctrl-C was echoed
    /// as ^C and interrupted nothing.)
    @Test func theTerminalIsItsControllingTerminalAndItIsInTheForeground() throws {
        let session = try Session("/bin/cat")
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "pid=,pgid=,tpgid=,tty=", "-p", "\(session.process.pid)"]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try ps.run()
        ps.waitUntilExit()
        let fields = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        #expect(fields.count == 4, "\(fields)")
        if fields.count == 4 {
            #expect(fields[0] == "\(session.process.pid)")
            #expect(fields[1] == fields[0])             // it leads its process group
            #expect(fields[2] == fields[0])             // which is the terminal's foreground group
            #expect(fields[3].hasPrefix("ttys"), "\(fields)")
        }
        // Ctrl-C is a signal to a program that does nothing about it.
        session.type("\u{03}")
        #expect(session.waitForEnd() == .signaled(SIGINT))
    }

    @Test func itLeadsASessionOfItsOwnAndInheritsNoDescriptors() throws {
        // Descriptors that are open in this (the parent) process must not be open in the program.
        let leaked = (0..<8).map { _ in open("/dev/null", O_RDONLY) }
        defer { leaked.forEach { close($0) } }
        let session = try Session(sh: "ps -o pid=,pgid=,sess= -p $$ | awk '{print ($1 == $2) ? \"leader\" : \"member\"}'; ls /dev/fd | tr '\\n' ' '")
        #expect(session.waitForEnd() == .exited(0))
        let lines = session.output.components(separatedBy: "\r\n")
        #expect(lines.first == "leader")
        // 0, 1, 2 and what ls itself opens to read the directory: not the eight from above,
        // nor anything else this process has open.
        #expect(lines.count > 1 && lines[1].split(separator: " ").count <= 5, "\(lines)")
    }

    @Test func environmentArgumentsAndDirectoryAreWhatWasGiven() throws {
        let folder = try Folder()
        let session = try Session("/bin/sh", ["-c", "echo \"$GREETING|$1|$2|$(pwd)|$#\"; env | wc -l", "name", "a b", "c'd"],
                                  environment: ["GREETING": "hello world", "PATH": "/usr/bin:/bin"], directory: folder.path)
        #expect(session.waitForEnd() == .exited(0))
        let lines = session.output.components(separatedBy: "\r\n")
        #expect(lines.first == "hello world|a b|c'd|\(folder.path)|2")
        // Nothing of this test process's environment: GREETING, PATH, and what sh adds itself.
        #expect(lines.count > 1 && (Int(lines[1].trimmingCharacters(in: .whitespaces)) ?? 99) <= 6, "\(lines)")
    }

    @Test func whatIsTypedReachesIt() throws {
        let session = try Session(sh: "read line; echo \"got <$line>\"")
        session.type("select 42;\r")
        #expect(session.waitForEnd() == .exited(0))
        #expect(session.output.contains("got <select 42;>"))
    }

    @Test func aLongPasteArrivesWhole() throws {
        let session = try Session(sh: "stty raw -echo; echo ready; wc -c")
        #expect(session.expect("ready"))
        session.type(String(repeating: "0123456789abcdef", count: 16 * 1024))       // 256 kB, far more than the terminal buffers
        session.type("\u{04}")
        usleep(300_000)
        session.process.hangUp(killAfter: 5)        // raw mode: Ctrl-D is a byte like any other; end wc by hanging up
        _ = session.waitForEnd()
        // wc was ended before it printed; what counts is that writing did not block or fail.
        #expect(session.ending != nil)
    }

    @Test func theWindowSizeIsTheTerminalsAndAChangeIsSignalled() throws {
        let session = try Session(sh: "stty size; trap 'stty size; exit 0' WINCH; echo ready; while :; do sleep 0.05; done",
                                  size: .init(columns: 120, rows: 36))
        #expect(session.expect("ready"))
        #expect(session.output.hasPrefix("36 120\r\n"))
        session.process.resize(to: .init(columns: 77, rows: 21))
        #expect(session.waitForEnd() == .exited(0))
        #expect(session.output.contains("21 77\r\n"))
    }

    /// The shell is in the foreground itself when Ctrl-C arrives (a loop of short sleeps), so
    /// its trap runs whenever the signal comes. (This test used to be `echo ready; sleep 30`.
    /// A Ctrl-C typed after "ready" and before the shell had started `sleep` reached the
    /// shell alone, and a shell runs a trap only when the command in the foreground has
    /// ended: 30 seconds later. Measured: 1 session in 100 with this test's wait for
    /// "ready", 1 in 4 when "ready" is looked for every millisecond; a second Ctrl-C always
    /// interrupted. The terminal delivered the signal every time.)
    @Test func controlCIsAnInterruptSignal() throws {
        let session = try Session(sh: "trap 'echo interrupted; exit 3' INT; echo ready; while :; do sleep 0.05; done")
        #expect(session.expect("ready"))
        session.type("\u{03}")
        #expect(session.waitForEnd() == .exited(3))
        #expect(session.output.contains("interrupted"))
    }

    /// Ctrl-C typed the moment the program has been started, many at once: by then the
    /// terminal is the program's controlling terminal, the program is its foreground process
    /// group and the terminal turns Ctrl-C into a signal (none of that is still being set up
    /// when the start returns). Not through a shell, which would hide it.
    @Test func controlCTypedTheMomentItHasStartedIsASignalToo() throws {
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var problems: [String] = []
            func add(_ problem: String) { lock.lock(); problems.append(problem); lock.unlock() }
        }
        let results = Results()
        for _ in 0..<5 {
            DispatchQueue.concurrentPerform(iterations: 16) { number in
                do {
                    let session = try Session("/bin/cat")
                    session.type("\u{03}")
                    let ending = session.waitForEnd(within: 20)
                    if ending != .signaled(SIGINT) {
                        results.add("\(number): ended \(String(describing: ending)), printed \(session.output.debugDescription)")
                        session.process.hangUp(killAfter: 0.2)
                    }
                } catch {
                    results.add("\(number): \(error)")
                }
            }
        }
        #expect(results.problems.isEmpty, "\(results.problems)")
    }

    @Test func controlDEndsTheInput() throws {
        let session = try Session(sh: "cat; echo end-of-input")
        usleep(200_000)
        session.type("\u{04}")
        #expect(session.waitForEnd() == .exited(0))
        #expect(session.output.contains("end-of-input"))
    }

    @Test func howItEnded() throws {
        #expect(try Session(sh: "exit 7").waitForEnd() == .exited(7))
        #expect(try Session(sh: "kill -TERM $$").waitForEnd() == .signaled(SIGTERM))
        #expect(PtyProcess.Ending(waitStatus: 0) == .exited(0))
        #expect(PtyProcess.Ending(waitStatus: 2 << 8) == .exited(2))
        #expect(PtyProcess.Ending(waitStatus: SIGSEGV | 0x80) == .signaled(SIGSEGV))      // with a core dump
    }

    @Test func aProgramThatEndsAtOnceIsStillReported() throws {
        for _ in 0..<20 {
            #expect(try Session("/usr/bin/true").waitForEnd() == .exited(0))
        }
    }

    @Test func theEndIsReportedAlsoWhenSomethingItStartedKeepsTheTerminal() throws {
        let session = try Session(sh: "(sleep 3 &) ; echo parent-done")
        let began = Date()
        #expect(session.waitForEnd() == .exited(0))
        #expect(Date().timeIntervalSince(began) < 2.5)
        #expect(session.output.contains("parent-done"))
    }

    /// Not through a shell: once in a dozen runs of this suite under heavy load, a shell that
    /// was waiting for its `sleep` when both were hung up ended with exit status 129 (128 +
    /// SIGHUP, the status of the `sleep` it had just collected) instead of by the signal.
    /// The program itself has nothing of its own to say about a hang-up.
    @Test func closingTheWindowHangsUp() throws {
        let session = try Session("/bin/sleep", ["30"])
        let began = Date()
        session.process.hangUp()
        #expect(session.waitForEnd() == .signaled(SIGHUP))
        #expect(Date().timeIntervalSince(began) < 1.5)
    }

    @Test func aProgramThatIgnoresTheHangUpIsKilledAfterTheGracePeriod() throws {
        let session = try Session(sh: "trap '' HUP; echo ready; while :; do sleep 0.1; done")
        #expect(session.expect("ready"))
        let began = Date()
        session.process.hangUp(killAfter: 0.5)
        #expect(session.waitForEnd() == .signaled(SIGKILL))
        let took = Date().timeIntervalSince(began)
        #expect(took >= 0.4 && took < 3)
    }

    @Test func whatItStartedIsHungUpToo() throws {
        let folder = try Folder()
        let note = folder.path + "/child-pid"
        let session = try Session(sh: "sleep 60 & echo $! > '\(note)'; echo ready; wait")
        #expect(session.expect("ready"))
        let child = pid_t(try String(contentsOfFile: note, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        #expect(child > 0 && kill(child, 0) == 0)
        session.process.hangUp()
        #expect(session.waitForEnd() != nil)
        usleep(200_000)
        #expect(kill(child, 0) != 0)        // gone
    }

    @Test func aProgramThatCannotBeStartedIsAnErrorNotACrash() throws {
        #expect(throws: PtyProcess.StartError.self) { _ = try Session("/nonexistent/duckdb") }
        do {
            _ = try Session("/nonexistent/duckdb")
        } catch let error as PtyProcess.StartError {
            #expect(error.code == ENOENT)
            #expect(error.localizedDescription == "starting /nonexistent/duckdb: No such file or directory")
        }
        let folder = try Folder()
        let notExecutable = try folder.write("not a program", to: "duckdb")
        #expect(throws: PtyProcess.StartError.self) { _ = try Session(notExecutable) }
        do {
            _ = try Session("/usr/bin/true", directory: "/nonexistent/directory")
            Issue.record("a directory that does not exist should be an error")
        } catch let error as PtyProcess.StartError {
            #expect(error.localizedDescription == "changing to /nonexistent/directory: No such file or directory")
        }
    }

    /// The window draws slower than the program prints (the next piece is only read when the
    /// last is drawn). A program that ends meanwhile has still printed all of it: the end is
    /// reported after the last piece, not a quarter of a second after the program ended.
    @Test func nothingIsLostWhenTheProgramEndsWhileTheWindowIsStillDrawing() throws {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var bytes = 0
            var tail: [UInt8] = []
            var bytesAtEnd: Int?
        }
        let seen = Seen()
        // 6 lines of 1000 characters, one every 50 ms, then a last line and the end.
        let script = "i=0; while [ $i -lt 6 ]; do printf '%01000d\\n' $i; sleep 0.05; i=$((i+1)); done; printf 'THE-LAST-LINE\\n'"
        let process = try PtyProcess(
            executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"], currentDirectory: nil,
            size: .init(columns: 80, rows: 24), callbackQueue: DispatchQueue(label: "test.slow-window"),
            onOutput: { more in
                usleep(300_000)                 // a window that takes its time
                seen.lock.lock(); seen.bytes += more.count; seen.tail = Array((seen.tail + more).suffix(64)); seen.lock.unlock()
            },
            onEnd: { _ in
                seen.lock.lock(); seen.bytesAtEnd = seen.bytes; seen.lock.unlock()
            })
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            seen.lock.lock(); let over = seen.bytesAtEnd != nil; seen.lock.unlock()
            if over { break }
            usleep(50_000)
        }
        usleep(300_000)
        seen.lock.lock(); defer { seen.lock.unlock() }
        #expect(seen.bytesAtEnd == 6 * 1002 + 15, "\(String(describing: seen.bytesAtEnd)) bytes had arrived when the end was reported")
        #expect(String(decoding: seen.tail, as: UTF8.self).hasSuffix("THE-LAST-LINE\r\n"))
        _ = process
    }

    /// A window that is closed lets go of its process object at once. The program is still
    /// collected when it ends (here: only on the kill after the grace period), not left
    /// behind as a zombie for as long as the app runs.
    @Test func aProgramWhoseWindowIsGoneIsStillCollected() throws {
        var session: Session? = try Session(sh: "trap '' HUP; echo ready; while :; do sleep 0.1; done")
        #expect(session!.expect("ready"))
        let pid = session!.process.pid
        session!.process.hangUp(killAfter: 0.3)
        session = nil                                   // the window and its controller are gone
        var gone = false
        for _ in 0..<60 where !gone {
            usleep(50_000)
            gone = kill(pid, 0) != 0 && errno == ESRCH   // a zombie still answers
        }
        #expect(gone, "process \(pid) is still there (a zombie, or never killed)")
        if !gone { kill(pid, SIGKILL); var status: Int32 = 0; waitpid(pid, &status, 0) }
    }

    /// The same without any hang-up: the object is simply let go of while the program runs.
    /// The terminal closes, the kernel hangs the program up, and it is collected.
    @Test func aProgramThatIsLetGoOfIsHungUpAndCollected() throws {
        var session: Session? = try Session(sh: "echo ready; sleep 30")
        #expect(session!.expect("ready"))
        let pid = session!.process.pid
        session = nil
        var gone = false
        for _ in 0..<60 where !gone {
            usleep(50_000)
            gone = kill(pid, 0) != 0 && errno == ESRCH
        }
        #expect(gone, "process \(pid) is still there (a zombie, or never hung up)")
        if !gone { kill(pid, SIGKILL); var status: Int32 = 0; waitpid(pid, &status, 0) }
    }

    /// Something is pasted into a program that does not read (it is busy), and the window is
    /// closed: the write that was waiting gives up, and the terminal's descriptor is closed.
    @Test func aPasteThatNobodyReadsDoesNotKeepTheTerminalOpenAfterTheEnd() throws {
        _ = try Session("/usr/bin/true").waitForEnd()
        let before = fewestOpenDescriptors()
        for _ in 0..<5 {
            let session = try Session(sh: "stty raw -echo; echo ready; sleep 30")
            #expect(session.expect("ready"))
            session.type(String(repeating: "x", count: 1024 * 1024))
            usleep(100_000)
            session.process.hangUp(killAfter: 1)
            #expect(session.waitForEnd() != nil)
        }
        let after = openDescriptorsSettled(atMost: before + 3)
        #expect(after <= before + 3, "before \(before), after \(after)")
    }

    /// Started from several threads at the same moment (the app starts them on its main
    /// thread; these tests run side by side): each gets a terminal of its own.
    @Test func startedAtTheSameMomentEachHasItsOwnTerminal() throws {
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var problems: [String] = []
            func add(_ problem: String) { lock.lock(); problems.append(problem); lock.unlock() }
        }
        let results = Results()
        for _ in 0..<5 {
            DispatchQueue.concurrentPerform(iterations: 16) { number in
                do {
                    let session = try Session(sh: "echo this-is-\(number)-")
                    let ending = session.waitForEnd()
                    if ending != .exited(0) { results.add("\(number): ended \(String(describing: ending))") }
                    if session.output != "this-is-\(number)-\r\n" { results.add("\(number): printed \(session.output.debugDescription)") }
                } catch {
                    results.add("\(number): \(error)")
                }
            }
        }
        #expect(results.problems.isEmpty, "\(results.problems)")
    }

    /// While other programs (or other threads) open and close terminals, the system now and then fails to make a
    /// new one, with a code that is no error number (-6), and makes it when asked again: a program is started all
    /// the same. (Seen: 64 of 9,000 starts with six processes at it, 8 of 1,500 with twelve threads.)
    @Test func aTerminalThatTheSystemFailsToMakeIsAskedForAgain() throws {
        final class Busy: @unchecked Sendable {
            private let lock = NSLock()
            private var over = false
            var isOver: Bool { lock.withLock { over } }
            func end() { lock.withLock { over = true } }
        }
        let busy = Busy()
        let others = DispatchGroup()
        for _ in 0..<12 {
            DispatchQueue.global().async(group: others) {
                while !busy.isOver {
                    var primary: Int32 = -1, secondary: Int32 = -1
                    if openpty(&primary, &secondary, nil, nil, nil) == 0 { close(secondary); close(primary) }
                }
            }
        }
        var problems: [String] = []
        for round in 0..<200 where problems.count < 5 {
            do {
                let session = try Session("/usr/bin/true")
                if session.waitForEnd() != .exited(0) { problems.append("\(round): ended \(String(describing: session.ending))") }
            } catch {
                problems.append("\(round): \(error)")
            }
        }
        busy.end()
        others.wait()
        #expect(problems.isEmpty, "\(problems)")
    }

    @Test func manyInARowLeaveNoDescriptorsBehind() throws {
        _ = try Session("/usr/bin/true").waitForEnd()
        let before = fewestOpenDescriptors()
        for _ in 0..<30 {
            let session = try Session(sh: "echo x")
            #expect(session.waitForEnd() == .exited(0))
        }
        let after = openDescriptorsSettled(atMost: before + 3)
        #expect(after <= before + 3, "before \(before), after \(after)")
    }
}

// MARK: - the end of the program and the window

@Suite struct WhenTheProgramEnds {
    @Test func quitClosesTheWindow() {
        #expect(SessionEnd.action(for: .exited(0), afterInput: true) == .closeWindow)
        #expect(SessionEnd.action(for: .exited(0), afterInput: false) == .closeWindow)
    }

    @Test func quitAfterAStatementFailedClosesItToo() {
        // DuckDB's shell exits with status 1 then (TheRealDuckDBOnThePseudoTerminal has the proof).
        #expect(SessionEnd.action(for: .exited(1), afterInput: true) == .closeWindow)
    }

    @Test func anErrorBeforeAnythingWasTypedKeepsTheWindowAndSaysWhat() {
        #expect(SessionEnd.action(for: .exited(1), afterInput: false) == .keepWindow(message: "duckdb ended with exit status 1."))
        #expect(SessionEnd.action(for: .exited(127), afterInput: false) == .keepWindow(message: "duckdb ended with exit status 127."))
    }

    @Test func aSignalAlwaysKeepsTheWindow() {
        #expect(SessionEnd.action(for: .signaled(SIGSEGV), afterInput: true) == .keepWindow(message: "duckdb was ended by signal 11 (SIGSEGV)."))
        #expect(SessionEnd.action(for: .signaled(SIGKILL), afterInput: false) == .keepWindow(message: "duckdb was ended by signal 9 (SIGKILL)."))
        #expect(SessionEnd.action(for: .signaled(99), afterInput: true) == .keepWindow(message: "duckdb was ended by signal 99."))
    }

    /// Cmd-C, Cmd-plus, Cmd-comma: the app's own commands, not something typed into DuckDB.
    /// A DuckDB that ends with an error status after only those keeps its window.
    @Test func aKeyPressedWithCommandIsNotSomethingTyped() {
        #expect(SessionEnd.keyCountsAsInput(withCommand: false))
        #expect(!SessionEnd.keyCountsAsInput(withCommand: true))
        let onlyMenuCommands = [true, true].contains { SessionEnd.keyCountsAsInput(withCommand: $0) }
        #expect(SessionEnd.action(for: .exited(1), afterInput: onlyMenuCommands) == .keepWindow(message: "duckdb ended with exit status 1."))
        let aLetterToo = [true, false].contains { SessionEnd.keyCountsAsInput(withCommand: $0) }
        #expect(SessionEnd.action(for: .exited(1), afterInput: aLetterToo) == .closeWindow)
    }

    @Test func aProgramThatDidNotStart() {
        #expect(SessionEnd.startFailureMessage(executable: "/Applications/DuckDB.app/Contents/Helpers/duckdb", reason: "starting it: No such file or directory")
                == "DuckDB could not be started.\nstarting it: No such file or directory\n/Applications/DuckDB.app/Contents/Helpers/duckdb")
    }
}

// MARK: - the environment

private let account = LoginEnvironment.Account(homeDirectory: "/Users/someone", userName: "someone", shellPath: "/bin/zsh")

@Suite struct TheEnvironmentOfAWindow {
    @Test func whatTheLoginShellReportedPlusWhatATerminalSets() {
        let captured = ["PATH": "/opt/homebrew/bin:/usr/bin:/bin", "LANG": "nl_NL.UTF-8", "EDITOR": "vim", "HOME": "/elsewhere",
                        "OLDPWD": "/tmp", "_": "/usr/bin/env", "TERM": "dumb", "DUCKDB_APP_TEST_INPUT": "x", "DUCKDB_APP_NO_UPDATE_CHECK": "1"]
        let environment = LoginEnvironment.session(captured: captured, inherited: ["PATH": "/usr/bin", "ONLY_THE_APP": "1"], account: account,
                                                   localeIdentifier: "en_US.UTF-8", appVersion: "2.0.1")
        #expect(environment["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin")
        #expect(environment["EDITOR"] == "vim")
        #expect(environment["LANG"] == "nl_NL.UTF-8")                   // the user's, not the default
        #expect(environment["TERM"] == "xterm-256color")
        #expect(environment["COLORTERM"] == "truecolor")
        #expect(environment["TERM_PROGRAM"] == "DuckDB")
        #expect(environment["TERM_PROGRAM_VERSION"] == "2.0.1")
        #expect(environment["HOME"] == "/Users/someone")
        #expect(environment["PWD"] == "/Users/someone")
        #expect(environment["USER"] == "someone")
        #expect(environment["LOGNAME"] == "someone")
        #expect(environment["SHELL"] == "/bin/zsh")
        #expect(environment["OLDPWD"] == nil)
        #expect(environment["_"] == nil)
        #expect(environment["ONLY_THE_APP"] == nil)
        #expect(environment["DUCKDB_APP_TEST_INPUT"] == nil)            // the app's test switches stay with the app
        #expect(environment["DUCKDB_APP_NO_UPDATE_CHECK"] == "1")       // the user's own setting does not
    }

    @Test func withoutTheLoginShellAPlainOneWithHomebrewOnThePath() {
        let environment = LoginEnvironment.session(captured: nil, inherited: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": "/var/tmp/x", "USER": "me"],
                                                   account: account, localeIdentifier: "en_US.UTF-8", appVersion: "2.0.1")
        #expect(environment["PATH"] == "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(environment["TMPDIR"] == "/var/tmp/x")
        #expect(environment["USER"] == "me")
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["TERM"] == "xterm-256color")
        #expect(environment["HOME"] == "/Users/someone")
    }

    @Test func aLocaleIsAlwaysThere() {
        func locale(_ captured: [String: String], _ identifier: String?) -> [String?] {
            let e = LoginEnvironment.session(captured: captured.merging(["PATH": "/bin"]) { a, _ in a }, inherited: [:], account: account,
                                             localeIdentifier: identifier, appVersion: "2.0.1")
            return [e["LANG"], e["LC_CTYPE"], e["LC_ALL"]]
        }
        #expect(locale([:], "de_DE.UTF-8") == ["de_DE.UTF-8", nil, nil])
        #expect(locale([:], nil) == [nil, "UTF-8", nil])                            // no such locale on the system
        #expect(locale(["LC_ALL": "C"], "de_DE.UTF-8") == [nil, nil, "C"])          // the user's choice stands
        #expect(locale(["LC_CTYPE": "en_US.UTF-8"], "de_DE.UTF-8") == [nil, "en_US.UTF-8", nil])
        #expect(locale(["LANG": ""], "de_DE.UTF-8") == ["de_DE.UTF-8", nil, nil])
    }

    @Test func theLocaleOfTheSystem() {
        #expect(LoginEnvironment.localeIdentifier(languageCode: "en", regionCode: "US") == "en_US.UTF-8")
        #expect(LoginEnvironment.localeIdentifier(languageCode: "xx", regionCode: "YY") == nil)
        #expect(LoginEnvironment.localeIdentifier(languageCode: "en", regionCode: nil) == nil)
        #expect(LoginEnvironment.localeIdentifier(languageCode: "../..", regionCode: "US") == nil)
    }

    @Test func whatIsPrintedCanBeReadBack() {
        let environment = ["PATH": "/a:/b", "MULTI": "line one\nline two", "EMPTY": "", "EQUALS": "a=b=c", "UNICODE": "ü ┌─┐"]
        #expect(LoginEnvironment.parse(LoginEnvironment.dump(environment)) == environment)
        // Whatever a startup file printed before stays out; a second answer wins over a first.
        let noisy = Data("Welcome!\nPATH=/wrong\n".utf8) + LoginEnvironment.dump(["PATH": "/first"]) + Data("noise".utf8) + LoginEnvironment.dump(environment)
        #expect(LoginEnvironment.parse(noisy) == environment)
    }

    @Test func halfAnAnswerIsNoAnswer() {
        let whole = LoginEnvironment.dump(["PATH": "/a", "X": "y"])
        #expect(LoginEnvironment.parse(whole.prefix(whole.count - 5)) == nil)
        #expect(LoginEnvironment.parse(Data()) == nil)
        #expect(LoginEnvironment.parse(Data("PATH=/a\n".utf8)) == nil)
        #expect(LoginEnvironment.parse(LoginEnvironment.dump(["X": "y"])) == nil)           // no PATH: not an environment
        #expect(LoginEnvironment.parse(LoginEnvironment.dump(["PATH": ""])) == nil)
    }

    @Test func howEachShellIsAsked() {
        let command = ["/Applications/Duck DB's.app/Contents/MacOS/DuckDB", "--print-environment"]
        #expect(LoginEnvironment.shellArguments(shellPath: "/bin/zsh", command: command)
                == ["-l", "-c", "DUCKDB_APP_ZDOTDIR=\"${ZDOTDIR-}\" exec \"$@\"", "zsh", "/Applications/Duck DB's.app/Contents/MacOS/DuckDB", "--print-environment"])
        #expect(LoginEnvironment.shellArguments(shellPath: "/opt/homebrew/bin/bash", command: command)?.prefix(4) == ["-l", "-c", "exec \"$@\"", "bash"])
        #expect(LoginEnvironment.shellArguments(shellPath: "/opt/homebrew/bin/fish", command: command)
                == ["-l", "-c", "exec '/Applications/Duck DB\\'s.app/Contents/MacOS/DuckDB' '--print-environment'"])
        #expect(LoginEnvironment.shellArguments(shellPath: "/bin/tcsh", command: command) == nil)
        #expect(LoginEnvironment.shellArguments(shellPath: "/opt/homebrew/bin/nu", command: command) == nil)
    }
}

/// Asks real shells, each with a home directory of its own. The program that prints the
/// environment is a script here (the app uses its own executable): the same format.
@Suite struct AskingTheLoginShell {
    private func dumper(in folder: Folder) throws -> [String] {
        [try folder.write("#!/bin/sh\nprintf '%s\\0' '\(LoginEnvironment.beginMarker)'\n/usr/bin/env -0\nprintf '%s\\0' '\(LoginEnvironment.endMarker)'\n",
                          to: "print environment", executable: true)]
    }
    private func start(home: Folder) -> [String: String] {
        ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color", "FROM_THE_APP": "yes"]
    }

    @Test func zshReadsZprofileAndZshenvButNotZshrc() throws {
        let home = try Folder()
        _ = try home.write("export FROM_ZSHENV=1\n", to: ".zshenv")
        _ = try home.write("export PATH=\"/opt/somewhere/bin:$PATH\"\nexport FROM_ZPROFILE='two words'\necho 'a startup file that talks'\n", to: ".zprofile")
        _ = try home.write("export FROM_ZSHRC=1\nread -q 'answer?Would you like to update? [Y/n] '\n", to: ".zshrc")
        let result = LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                              homeDirectory: home.path, timeout: 10)
        let environment = try result.get()
        #expect(environment["PATH"]?.hasPrefix("/opt/somewhere/bin:") == true)
        #expect(environment["FROM_ZPROFILE"] == "two words")
        #expect(environment["FROM_ZSHENV"] == "1")
        #expect(environment["FROM_ZSHRC"] == nil)
        #expect(environment["FROM_THE_APP"] == "yes")
    }

    @Test func bashReadsItsProfile() throws {
        let home = try Folder()
        _ = try home.write("export FROM_BASH_PROFILE=1\nexport PATH=\"$HOME/bin:$PATH\"\n", to: ".bash_profile")
        let result = LoginEnvironment.capture(shellPath: "/bin/bash", command: try dumper(in: home), environment: start(home: home),
                                              homeDirectory: home.path, timeout: 10)
        let environment = try result.get()
        #expect(environment["FROM_BASH_PROFILE"] == "1")
        #expect(environment["PATH"]?.hasPrefix(home.path + "/bin:") == true)
    }

    @Test func aStartupFileThatWaitsForTheKeyboardGetsNothingAndGoesOn() throws {
        let home = try Folder()
        _ = try home.write("read answer\nexport AFTER_THE_QUESTION=1\n", to: ".zprofile")
        let began = Date()
        let environment = try LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                                       homeDirectory: home.path, timeout: 10).get()
        #expect(environment["AFTER_THE_QUESTION"] == "1")
        #expect(Date().timeIntervalSince(began) < 5)
    }

    /// zsh's ZDOTDIR, set in ~/.zshenv without `export` as it often is: the shell says what
    /// it is (the app's PATH lines go to the .zshrc there), and DuckDB does not get the name.
    @Test func zshSaysWhatItsZdotdirIs() throws {
        let home = try Folder()
        _ = try home.write("ZDOTDIR=\"$HOME/dot files\"\n", to: ".zshenv")
        let captured = try LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                                    homeDirectory: home.path, timeout: 20).get()
        #expect(captured["ZDOTDIR"] == nil)
        #expect(captured[LoginEnvironment.zdotdirVariable] == home.path + "/dot files")
        #expect(SessionStart.Answer(environment: captured, zdotdir: captured[LoginEnvironment.zdotdirVariable]).zdotdir == home.path + "/dot files")
        let account = LoginEnvironment.Account(homeDirectory: home.path, userName: "someone", shellPath: "/bin/zsh")
        let session = LoginEnvironment.session(captured: captured, inherited: [:], account: account, localeIdentifier: nil, appVersion: "test")
        #expect(session[LoginEnvironment.zdotdirVariable] == nil)
        // None: empty, which is "none".
        let plain = try Folder()
        let without = try LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: plain), environment: start(home: plain),
                                                   homeDirectory: plain.path, timeout: 20).get()
        #expect(without[LoginEnvironment.zdotdirVariable] == "")
        #expect(SessionStart.Answer(environment: without, zdotdir: without[LoginEnvironment.zdotdirVariable]).zdotdir == nil)
    }

    @Test func aShellThatTakesTooLongIsGivenUpOn() throws {
        let home = try Folder()
        _ = try home.write("sleep 30\n", to: ".zprofile")
        let began = Date()
        let result = LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                              homeDirectory: home.path, timeout: 1)
        #expect(result == .failure(.timedOut))
        let took = Date().timeIntervalSince(began)
        #expect(took >= 0.9 && took < 4)
    }

    @Test func aBrokenStartupFileOrShellIsAFailureNotAHang() throws {
        let home = try Folder()
        _ = try home.write("exit 3\n", to: ".zprofile")
        #expect(LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                         homeDirectory: home.path, timeout: 10) == .failure(.noAnswer))
        #expect(LoginEnvironment.capture(shellPath: "/bin/tcsh", command: try dumper(in: home), environment: start(home: home),
                                         homeDirectory: home.path, timeout: 10) == .failure(.unknownShell("/bin/tcsh")))
        if case .failure(.didNotStart) = LoginEnvironment.capture(shellPath: "/nonexistent/zsh", command: try dumper(in: home), environment: start(home: home),
                                                                  homeDirectory: home.path, timeout: 10) {} else {
            Issue.record("a shell that does not exist should be reported as not started")
        }
    }

    @Test func aSyntaxErrorInAStartupFileStillGivesAnEnvironment() throws {
        let home = try Folder()
        _ = try home.write("export BEFORE=1\nif then fi (\nexport AFTER=1\n", to: ".zprofile")
        let environment = try LoginEnvironment.capture(shellPath: "/bin/zsh", command: try dumper(in: home), environment: start(home: home),
                                                       homeDirectory: home.path, timeout: 10).get()
        #expect(environment["BEFORE"] == "1")
        #expect(environment["PATH"] != nil)
    }
}

// MARK: - shells that misbehave

/// "It is just not clear how broken people's login shell configurations are": whatever the
/// shell does, it cannot ask anybody anything, nothing of it stays behind, and no window
/// waits for it. The shells here are scripts named `zsh` (the app goes by the name).
@Suite struct ALoginShellThatMisbehaves {
    private func dumper(in folder: Folder) throws -> [String] {
        [try folder.write("#!/bin/sh\nprintf '%s\\0' '\(LoginEnvironment.beginMarker)'\n/usr/bin/env -0\nprintf '%s\\0' '\(LoginEnvironment.endMarker)'\n",
                          to: "print environment", executable: true)]
    }
    /// A "shell" that does `body` and then what a shell does with the app's request.
    private func shell(in folder: Folder, _ body: String) throws -> String {
        try FileManager.default.createDirectory(atPath: folder.path + "/bin", withIntermediateDirectories: true)
        return try folder.write("#!/bin/sh\n\(body)\nshift 4\nexec \"$@\"\n", to: "bin/zsh", executable: true)
    }
    private func start(home: Folder) -> [String: String] {
        ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color", "FROM_THE_APP": "yes"]
    }
    private func isGone(_ pid: Int32) -> Bool {
        for _ in 0..<500 {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(10_000)
        }
        return false
    }
    private func pid(in folder: Folder, _ name: String) -> Int32? {
        for _ in 0..<500 {
            if let text = try? String(contentsOfFile: folder.path + "/" + name, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            usleep(10_000)
        }
        return nil
    }

    @Test func oneThatNeverReturnsIsKilledAtTheLimit() throws {
        let home = try Folder()
        let shell = try shell(in: home, "echo $$ > \"$HOME/shell.pid\"\nsleep 1000")
        let result = LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 6)
        #expect(result == .failure(.timedOut))
        let shellPid = try #require(pid(in: home, "shell.pid"))
        #expect(isGone(shellPid))
    }

    /// And what it was running at that moment (the `sleep`), and what a startup file left
    /// in the background: the whole process group goes.
    @Test func whatItStartedGoesWithIt() throws {
        let home = try Folder()
        let hanging = try shell(in: home, "sleep 1001 &\necho $! > \"$HOME/background.pid\"\nsleep 1002 &\necho $! > \"$HOME/foreground.pid\"\nwait")
        #expect(LoginEnvironment.capture(shellPath: hanging, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 6) == .failure(.timedOut))
        #expect(isGone(try #require(pid(in: home, "background.pid"))))
        #expect(isGone(try #require(pid(in: home, "foreground.pid"))))

        // A shell that answers properly and leaves a child behind that outlives it.
        let other = try Folder()
        let leaving = try shell(in: other, "sleep 1003 > /dev/null 2>&1 &\necho $! > \"$HOME/child.pid\"")
        let environment = try LoginEnvironment.capture(shellPath: leaving, command: try dumper(in: other), environment: start(home: other), homeDirectory: other.path, timeout: 20).get()
        #expect(environment["FROM_THE_APP"] == "yes")
        #expect(isGone(try #require(pid(in: other, "child.pid"))))
    }

    @Test func oneThatReadsFromStandardInputGetsNothingAndGoesOn() throws {
        let home = try Folder()
        let shell = try shell(in: home, "printf 'Would you like to update? [Y/n] '\nread answer\necho \"answer=[$answer]\" > \"$HOME/answer\"")
        let environment = try LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 20).get()
        #expect(environment["FROM_THE_APP"] == "yes")
        #expect(try String(contentsOfFile: home.path + "/answer", encoding: .utf8) == "answer=[]\n")
    }

    /// No terminal to ask on: the shell is in a session of its own, without one.
    @Test func oneThatOpensTheTerminalCannot() throws {
        let home = try Folder()
        let shell = try shell(in: home, "if (printf 'Password: ' > /dev/tty) 2>/dev/null; then echo yes > \"$HOME/tty\"; else echo no > \"$HOME/tty\"; fi\n"
                              + "ps -o pid=,pgid=,sess= -p $$ > \"$HOME/ps\"")
        let environment = try LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 20).get()
        #expect(environment["FROM_THE_APP"] == "yes")
        #expect(try String(contentsOfFile: home.path + "/tty", encoding: .utf8) == "no\n")
        // The leader of a process group of its own.
        let fields = try String(contentsOfFile: home.path + "/ps", encoding: .utf8).split(separator: " ", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        #expect(fields.count >= 3 && fields[0] == fields[1], "\(fields)")
    }

    @Test func megabytesOfBannerBeforeTheAnswerAreReadAndLeftOut() throws {
        let home = try Folder()
        let shell = try shell(in: home, "/usr/bin/head -c 8000000 /dev/zero | /usr/bin/tr '\\0' 'x'\necho\necho '\(LoginEnvironment.beginMarker) is what a banner may say too'")
        let environment = try LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 30).get()
        #expect(environment["FROM_THE_APP"] == "yes")
        #expect(environment["HOME"] == home.path)
    }

    /// What quiets the usual frameworks is for the shell only.
    @Test func theShellIsToldToStayQuietAndDuckDBIsNot() throws {
        let home = try Folder()
        let shell = try shell(in: home, "env > \"$HOME/seen\"\nexport ZSH_DISABLE_COMPFIX=mine")
        var given = start(home: home)
        given["DISABLE_UPDATE_PROMPT"] = "false"                // the person's own, from the app's environment
        let environment = try LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: given, homeDirectory: home.path, timeout: 20).get()
        let seen = try String(contentsOfFile: home.path + "/seen", encoding: .utf8)
        for (name, value) in LoginEnvironment.quietVariables { #expect(seen.contains("\(name)=\(value)\n"), "\(name)") }
        #expect(environment["DISABLE_AUTO_UPDATE"] == nil)
        #expect(environment["DISABLE_UPDATE_PROMPT"] == "false")
        #expect(environment["ZSH_DISABLE_COMPFIX"] == "mine")       // a startup file set it: the person's
        #expect(environment["TERM"] == "xterm-256color")
    }

    @Test func anAnswerWithoutAHomeOrAPathIsNone() throws {
        let home = try Folder()
        let noHome = try shell(in: home, "unset HOME")
        #expect(LoginEnvironment.capture(shellPath: noHome, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 20) == .failure(.noAnswer))
        let other = try Folder()
        let garbage = try shell(in: other, "printf '%s\\0PATH=\\0%s\\0' '\(LoginEnvironment.beginMarker)' '\(LoginEnvironment.endMarker)'\nexit 0")
        #expect(LoginEnvironment.capture(shellPath: garbage, command: try dumper(in: other), environment: start(home: other), homeDirectory: other.path, timeout: 20) == .failure(.noAnswer))
    }

    /// The app's descriptors (the terminals of its windows) are not the shell's.
    @Test func theShellHasNoneOfTheAppsDescriptors() throws {
        let home = try Folder()
        let shell = try shell(in: home, "ls /dev/fd > \"$HOME/fds\"")
        // Without close-on-exec, and at a number the shell's own `ls` cannot come to use for the
        // folder it reads (it takes the lowest free ones: with a low number here the test said
        // "inherited" about a descriptor that `ls` had opened itself).
        let low = open("/dev/null", O_RDONLY)
        let extra = fcntl(low, F_DUPFD, 200)
        close(low)
        #expect(extra >= 200)
        defer { close(extra) }
        _ = try LoginEnvironment.capture(shellPath: shell, command: try dumper(in: home), environment: start(home: home), homeDirectory: home.path, timeout: 20).get()
        let open = try String(contentsOfFile: home.path + "/fds", encoding: .utf8).split(separator: "\n").compactMap { Int32($0) }
        #expect(!open.contains(extra), "\(open)")
    }
}

/// A window never waits for the shell (SessionStart): the shell's environment if it is
/// there, else the plain one, in the same call.
@Suite struct AWindowNeverWaitsForTheShell {
    private let plain = ["PATH": LoginEnvironment.fallbackPath]

    @Test func theShellsEnvironmentWhenItIsThere() {
        let start = SessionStart.environment(answer: .init(environment: ["PATH": "/from/the/shell"]), plain: plain)
        #expect(start.environment == ["PATH": "/from/the/shell"])
        #expect(start.source == .shell)
        #expect(SessionStart.note(for: .shell) == nil)
    }

    @Test func thePlainOneAtOnceWhenTheShellHasNotAnswered() {
        let start = SessionStart.environment(answer: nil, plain: plain)
        #expect(start.environment == plain)
        #expect(start.source == .shellNotYet)
        #expect(SessionStart.note(for: .shellNotYet) == "Started without your shell environment (the login shell had not answered yet). New tabs will have it.")
    }

    @Test func thePlainOneWhenTheShellWasGivenUpOn() {
        let start = SessionStart.environment(answer: .init(environment: nil), plain: plain)
        #expect(start.environment == plain)
        #expect(start.source == .shellFailed)
        #expect(SessionStart.note(for: .shellFailed) == "Started without your shell environment (the login shell did not give one).")
    }

    /// With a shell that never answers: the first window has its environment in the call
    /// that asks, the second one too, and the one opened after the answer has the shell's.
    @Test func aShellThatHangsHoldsNoWindowUp() {
        let go = DispatchSemaphore(value: 0)
        let request = EnvironmentRequest<SessionStart.Answer>(callbackQueue: DispatchQueue(label: "test.environment")) {
            go.wait()
            return SessionStart.Answer(environment: ["PATH": "/late"])
        }
        var sources: [SessionStart.Source] = []
        for _ in 0..<2 { sources.append(SessionStart.environment(answer: request.ifReady, plain: plain).source) }
        #expect(sources == [.shellNotYet, .shellNotYet])
        let arrived = DispatchSemaphore(value: 0)
        request.whenReady { _ in arrived.signal() }             // what can wait (the look at the PATH) is told
        go.signal()
        #expect(arrived.wait(timeout: .now() + 30) == .success)
        let later = SessionStart.environment(answer: request.ifReady, plain: plain)
        #expect(later.source == .shell)
        #expect(later.environment == ["PATH": "/late"])
    }
}

// MARK: - the real DuckDB

/// The DuckDB command line client that scripts/fetch-duckdb.sh left in build/duckdb/<version>,
/// run where it is (never a copy: a copied binary is killed for its signature). Each test
/// gives it a home directory of its own, so the real ~/.duckdbrc and ~/.duckdb_history are
/// neither read nor written.
private enum BundledCLI {
    static let path: String? = {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = repository.appendingPathComponent("build/duckdb")
        let versions = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.first?.isNumber == true }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let latest = versions.last else { return nil }
        let cli = directory.appendingPathComponent(latest).appendingPathComponent("duckdb").path
        return FileManager.default.isExecutableFile(atPath: cli) ? cli : nil
    }()
    static var isThere: Bool { path != nil }

    static func start(home: Folder, columns: Int = 120, rows: Int = 36, extra: [String: String] = [:]) throws -> Session {
        var environment = LoginEnvironment.session(
            captured: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], inherited: [:],
            account: .init(homeDirectory: home.path, userName: NSUserName(), shellPath: "/bin/zsh"),
            localeIdentifier: "en_US.UTF-8", appVersion: "test")
        environment.merge(extra) { _, new in new }
        let session = try Session(path!, environment: environment, directory: home.path, size: .init(columns: columns, rows: rows))
        // The banner, then the prompt.
        #expect(session.expect("D ", within: 20), "no prompt: \(session.output.debugDescription)")
        return session
    }

    /// Types a line and waits for the prompt that follows its result.
    static func run(_ line: String, in session: Session, expecting text: String, within seconds: Double = 20) -> String {
        let mark = session.mark
        session.type(line + "\r")
        #expect(session.expect(text, since: mark, within: seconds), "no \(text.debugDescription) after \(line.debugDescription): \(session.output(since: mark).debugDescription)")
        usleep(150_000)
        return plain(session.output(since: mark))
    }
}

@Suite(.enabled(if: BundledCLI.isThere, "build/duckdb/<version>/duckdb is not there: run scripts/fetch-duckdb.sh"), .serialized)
struct TheRealDuckDBOnThePseudoTerminal {
    @Test func aQueryItsResultAndQuit() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        #expect(plain(session.output).contains("DuckDB v"))
        let result = BundledCLI.run("select 6 * 7 as answer, 'ü' as umlaut;", in: session, expecting: "42")
        #expect(result.contains("answer"))
        #expect(result.contains("┌") && result.contains("│") && result.contains("└"))       // box drawing, as UTF-8
        #expect(result.contains("ü"))
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
        // It took the home directory it was given: the history is there, not in the real one.
        #expect(FileManager.default.fileExists(atPath: home.path + "/.duckdb_history"))
    }

    @Test func itSeesATerminalAndUsesColours() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        let mark = session.mark
        session.type("select 'text' as s, 1 as n;\r")
        #expect(session.expect("text", since: mark))
        usleep(300_000)
        // Escape sequences in what it echoes and prints: the line editor and the highlighting are on.
        #expect(session.output(since: mark).contains("\u{1b}["))
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func controlDOnAnEmptyLineQuits() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        session.type("\u{04}")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func controlCInterruptsARunningQueryAndThePromptComesBack() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        let mark = session.mark
        session.type("select count(*) from range(100000000000) t(i) where i % 7 = 3;\r")      // minutes, left alone
        usleep(1_500_000)
        #expect(session.process.isRunning)
        let interrupted = session.mark
        session.type("\u{03}")
        // The terminal echoes ^C, DuckDB gives up the query and shows its prompt again.
        #expect(session.expect("^C", since: mark, within: 5))
        #expect(session.expect(" D ", since: interrupted, within: 10), "\(session.output(since: mark).debugDescription)")
        // Still there, and answering.
        let result = BundledCLI.run("select 40 + 3 as after_interrupt;", in: session, expecting: "43")
        #expect(result.contains("after_interrupt"))
        session.type(".quit\r")
        // A statement failed (it was interrupted): DuckDB's shell reports that as status 1.
        #expect(session.waitForEnd() == .exited(1))
    }

    @Test func aStatementOverSeveralLines() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        let mark = session.mark
        session.type("select\r")
        usleep(300_000)
        session.type("  1000 + 234 as several_lines\r")
        usleep(300_000)
        session.type(";\r")
        #expect(session.expect("1234", since: mark))
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func upArrowBringsBackTheLastStatement() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        _ = BundledCLI.run("select 111 * 3 as first_time;", in: session, expecting: "333")
        let mark = session.mark
        session.type("\u{1b}[A")            // cursor up
        usleep(400_000)
        session.type("\r")
        #expect(session.expect("333", since: mark))
        #expect(plain(session.output(since: mark)).contains("first_time"))
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func aWideTableFollowsTheWidthOfTheWindow() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home, columns: 200)
        let columns = (1...40).map { "\($0 * 1_000_000) as column_number_\($0)" }.joined(separator: ", ")
        func widestLine(_ text: String) -> Int {
            text.components(separatedBy: "\r\n").filter { $0.contains("│") || $0.contains("─") }.map { $0.trimmingCharacters(in: .whitespaces).count }.max() ?? 0
        }
        let wide = widestLine(BundledCLI.run("select \(columns);", in: session, expecting: "└"))
        #expect(wide > 150 && wide <= 200, "\(wide)")
        // The window is made narrower: the terminal is told, DuckDB gets SIGWINCH and leaves
        // columns out. (Below 80 characters or so it does not go, whatever the window.)
        session.process.resize(to: .init(columns: 100, rows: 30))
        usleep(300_000)
        let narrow = widestLine(BundledCLI.run("select \(columns);", in: session, expecting: "└"))
        #expect(narrow > 60 && narrow <= 100, "\(narrow)")
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func pastedLinesArriveAsOneStatement() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        // What the terminal view sends for a paste when the program has asked for bracketed
        // paste (ESC [ ? 2004 h): the text between two markers. Whether DuckDB asks is noted.
        let asksForBracketedPaste = session.output.contains("\u{1b}[?2004h")
        let mark = session.mark
        let sql = "select 5000 + 55 as pasted\nunion all\nselect 6066;"
        session.type(asksForBracketedPaste ? "\u{1b}[200~" + sql + "\u{1b}[201~" : sql.replacingOccurrences(of: "\n", with: "\r"))
        usleep(300_000)
        session.type("\r")
        #expect(session.expect("5055", since: mark) && session.expect("6066", since: mark),
                "bracketed paste asked for: \(asksForBracketedPaste); \(session.output(since: mark).debugDescription)")
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    /// The bytes the window sends for Home and End are the ones DuckDB's line editor takes for them.
    @Test func homeAndEndMoveToTheEndsOfTheLine() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        let mark = session.mark
        func key(_ text: String) -> String { String(decoding: TerminalKeys.bytes(characters: text, charactersIgnoringModifiers: text, option: false, control: false, command: false, shift: false, applicationCursor: false, alternateScreen: false) ?? [], as: UTF8.self) }
        session.type("4000 + 44 as")
        usleep(200_000)
        session.type(key("\u{f729}") + "select ")
        usleep(200_000)
        session.type(key("\u{f72b}") + " moved;\r")
        #expect(session.expect("4044", since: mark) && session.expect("moved", since: mark), "\(session.output(since: mark).debugDescription)")
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }

    @Test func aHangUpEndsIt() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        session.process.hangUp()
        #expect(session.waitForEnd() == .signaled(SIGHUP))
    }

    /// Why SessionEnd closes the window on a non-zero exit status once something was typed.
    @Test func quitAfterAFailedStatementIsExitStatus1() throws {
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        _ = BundledCLI.run("select * from no_such_table;", in: session, expecting: "no_such_table")
        usleep(300_000)
        _ = BundledCLI.run("select 1 as fine_again;", in: session, expecting: "fine_again")
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(1))
    }

    @Test func itAsksTheTerminalAboutItselfAtStartAndWaitsFiveSecondsForNoAnswer() throws {
        // What the window's terminal emulation has to answer (SwiftTerm does): ESC ] 11 ; ? BEL
        // (what is your background colour) and ESC [ c (what are you).
        let home = try Folder()
        let session = try BundledCLI.start(home: home)
        #expect(session.output.hasPrefix("\u{1b}]11;?\u{07}\u{1b}[c"), "\(session.output.prefix(40).debugDescription)")
        #expect(!session.output.contains("Timeout"))
        session.type(".quit\r")
        #expect(session.waitForEnd() == .exited(0))
    }
}

// MARK: - the environment, asked for once and early

/// The app asks the login shell for the environment first of all, before there is a window
/// (EnvironmentRequest); a window takes it when it opens, if it is there.
@Suite struct TheEnvironmentIsAskedForOnceAndEarly {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var order: [String] = []
        func add() { lock.lock(); value += 1; lock.unlock() }
        func note(_ what: String) { lock.lock(); order.append(what); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        var notes: [String] { lock.lock(); defer { lock.unlock() }; return order }
    }

    @Test func theWorkBeginsWhenTheRequestIsMadeNotWhenAWindowAsks() {
        let counter = Counter()
        let request = EnvironmentRequest(callbackQueue: DispatchQueue(label: "test.environment")) {
            counter.add()
            return ["PATH": "/from/the/shell"]
        }
        for _ in 0..<200 where request.ifReady == nil { usleep(5_000) }
        #expect(counter.count == 1)                     // nobody has asked yet
        #expect(request.ifReady == ["PATH": "/from/the/shell"])
    }

    /// Every window but perhaps the first: no waiting, no hop to another thread, nothing
    /// asked of the shell a second time.
    @Test func aWindowThatAsksAfterwardsGetsItAtOnceInTheSameCall() {
        let counter = Counter()
        let request = EnvironmentRequest(callbackQueue: DispatchQueue(label: "test.environment")) {
            counter.add()
            return ["PATH": "/from/the/shell"]
        }
        for _ in 0..<200 where request.ifReady == nil { usleep(5_000) }
        for _ in 0..<3 {
            var got: [String: String]?
            request.whenReady { got = $0 }
            #expect(got == ["PATH": "/from/the/shell"])       // before whenReady returned
        }
        #expect(counter.count == 1)
    }

    @Test func windowsThatAskBeforeItIsKnownAreToldInOrderAsSoonAsItIs() {
        let counter = Counter()
        let go = DispatchSemaphore(value: 0)
        let request = EnvironmentRequest(callbackQueue: DispatchQueue(label: "test.environment")) {
            go.wait()
            return ["PATH": "/late"]
        }
        request.whenReady { _ in counter.note("first") }
        request.whenReady { _ in counter.note("second") }
        usleep(50_000)
        #expect(counter.notes.isEmpty)
        go.signal()
        for _ in 0..<200 where counter.notes.count < 2 { usleep(5_000) }
        #expect(counter.notes == ["first", "second"])
        request.whenReady { _ in counter.note("third") }
        #expect(counter.notes == ["first", "second", "third"])
    }

    /// A login shell that hangs in a startup file is given up on at its time limit; who
    /// waited for it (the look at the PATH; no window does) is told then.
    @Test func aShellThatHangsIsGivenUpOnAtItsTimeLimit() throws {
        let home = try Folder()
        _ = try home.write("sleep 30\n", to: ".zprofile")
        let dumper = [try home.write("#!/bin/sh\nprintf '%s\\0' '\(LoginEnvironment.beginMarker)'\n/usr/bin/env -0\nprintf '%s\\0' '\(LoginEnvironment.endMarker)'\n",
                                     to: "print environment", executable: true)]
        let homePath = home.path
        let account = LoginEnvironment.Account(homeDirectory: homePath, userName: "someone", shellPath: "/bin/zsh")
        let began = Date()
        let request = EnvironmentRequest(callbackQueue: DispatchQueue(label: "test.environment")) {
            let captured = try? LoginEnvironment.capture(shellPath: "/bin/zsh", command: dumper, environment: ["HOME": homePath, "PATH": "/usr/bin:/bin"],
                                                         homeDirectory: homePath, timeout: 0.5).get()
            return LoginEnvironment.session(captured: captured, inherited: ["PATH": "/usr/bin:/bin"], account: account, localeIdentifier: "en_US.UTF-8", appVersion: "test")
        }
        let got = DispatchSemaphore(value: 0)
        let counter = Counter()
        request.whenReady { environment in
            counter.note(environment["PATH"] ?? "")
            got.signal()
        }
        #expect(got.wait(timeout: .now() + 10) == .success)
        let took = Date().timeIntervalSince(began)
        #expect(took >= 0.4 && took < 4, "\(took) s")
        #expect(counter.notes == [LoginEnvironment.fallbackPath])
    }
}
