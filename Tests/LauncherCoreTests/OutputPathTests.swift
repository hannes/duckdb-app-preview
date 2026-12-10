// The way from the program to the window, without the window: what a program prints arrives
// whole and in order however much it is, and Ctrl-C still gets through while it prints.
// The last suite only runs when asked (DUCKDB_APP_PERF=1): it measures, against the real
// DuckDB client, what a key press costs before the window has anything to draw, and how fast
// a large result comes through. scripts/perf/README.md has how the numbers are used.
import Foundation
import Testing
@testable import LauncherCore

/// A program on a pseudo-terminal whose output is counted and kept, with the time of each piece.
private final class Stream: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var pieces: [(time: Double, count: Int)] = []
    private var end: PtyProcess.Ending?
    private(set) var process: PtyProcess!
    /// Called for each piece, on the callback queue (a window that draws would be here).
    var onPiece: (([UInt8]) -> Void)?

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

    init(_ executable: String, _ arguments: [String] = [], environment: [String: String] = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
         directory: String? = nil, columns: Int = 120) throws {
        process = try PtyProcess(
            executable: executable, arguments: arguments, environment: environment, currentDirectory: directory,
            size: .init(columns: columns, rows: 36), callbackQueue: DispatchQueue(label: "test.stream"),
            onOutput: { [weak self] more in
                guard let self else { return }
                let time = Self.now()
                self.lock.lock(); self.bytes.append(contentsOf: more); self.pieces.append((time, more.count)); self.lock.unlock()
                // DuckDB asks what kind of terminal this is and waits for the answer.
                if more.count < 4096, String(decoding: more, as: UTF8.self).contains("\u{1b}[c") {
                    self.process?.write(Array("\u{1b}[?62;c".utf8))
                }
                self.onPiece?(more)
            },
            onEnd: { [weak self] ending in
                guard let self else { return }
                self.lock.lock(); self.end = ending; self.lock.unlock()
            })
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return bytes.count }
    var all: [UInt8] { lock.lock(); defer { lock.unlock() }; return bytes }
    var ending: PtyProcess.Ending? { lock.lock(); defer { lock.unlock() }; return end }
    func pieces(since mark: Int) -> [(time: Double, count: Int)] {
        lock.lock(); defer { lock.unlock() }
        var seen = 0
        return pieces.filter { piece in defer { seen += piece.count }; return seen >= mark }
    }
    func text(since mark: Int) -> String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes[min(mark, bytes.count)...], as: UTF8.self)
    }
    func type(_ text: String) { process.write(Array(text.utf8)) }

    @discardableResult
    func expect(_ text: String, since mark: Int = 0, within seconds: Double = 20) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if self.text(since: mark).contains(text) { return true }
            usleep(5_000)
        }
        return self.text(since: mark).contains(text)
    }
    func waitForEnd(within seconds: Double = 60) -> PtyProcess.Ending? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let ending { return ending }
            usleep(10_000)
        }
        return ending
    }
    /// Waits until nothing has arrived for `quiet` seconds; returns how many bytes there are.
    func settle(quiet: Double = 0.15, within seconds: Double = 60) -> Int {
        let deadline = Date().addingTimeInterval(seconds)
        var last = count
        var since = Date()
        while Date() < deadline {
            usleep(5_000)
            let now = count
            if now != last { last = now; since = Date() } else if Date().timeIntervalSince(since) >= quiet { break }
        }
        return last
    }
}

@Suite struct WhatAProgramPrintsOnItsWayToTheWindow {
    /// 300,000 numbered lines (1.9 MB): every byte, in order, nothing added, dropped or moved.
    /// The terminal is told not to turn \n into \r\n: when it does, macOS itself now and then
    /// writes \r\r\n (the kernel puts the \r into a full buffer, cannot add the \n, and starts
    /// that character again later); a window shows the same either way, a comparison does not.
    @Test func aLargeOutputArrivesByteForByte() throws {
        let stream = try Stream("/bin/sh", ["-c", "stty -opost; seq 1 300000"])
        #expect(stream.waitForEnd() == .exited(0))
        var expected: [UInt8] = []
        expected.reserveCapacity(2_000_000)
        for number in 1...300_000 { expected.append(contentsOf: Array("\(number)\n".utf8)) }
        let got = stream.all
        #expect(got.count == expected.count)
        if got != expected {
            let first = zip(got, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(got.count, expected.count)
            Issue.record("the output differs from byte \(first) on: \(String(decoding: got[max(0, first - 20)..<min(got.count, first + 20)], as: UTF8.self).debugDescription)")
        }
    }

    /// The same when the window is slow (each piece takes it a millisecond) and the pieces
    /// are binary: all 256 byte values, in a terminal that passes them through untouched.
    @Test func binaryOutputThroughASlowWindowArrivesByteForByte() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("output-path-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var content: [UInt8] = []
        for round in 0..<2048 { for value in 0..<256 { content.append(UInt8((value + round) % 256)) } }        // 512 kB
        let file = folder.appendingPathComponent("bytes")
        try Data(content).write(to: file)
        let stream = try Stream("/bin/sh", ["-c", "stty raw -echo; cat '\(file.path)'"])
        stream.onPiece = { _ in usleep(1_000) }
        #expect(stream.waitForEnd() == .exited(0))
        #expect(stream.all == content)
    }

    /// A program that is busy and reads nothing, with more pasted than the terminal holds for it: Ctrl-C still
    /// reaches it. (It waited behind the rest of what was pasted, which nothing took: no key could stop the program.)
    @Test func controlCGetsThroughWhileWhatWasPastedWaits() throws {
        let stream = try Stream("/bin/sh", ["-c", "trap 'echo interrupted; exit 3' INT; echo ready; while :; do sleep 0.05; done"])
        #expect(stream.expect("ready"))
        stream.type(String(repeating: "SELECT 42;\n", count: 20_000))          // 220 kB of lines
        usleep(300_000)
        stream.process.write([0x03])
        #expect(stream.waitForEnd(within: 5) == .exited(3))
        if stream.ending == nil { stream.process.hangUp(killAfter: 0.1); _ = stream.waitForEnd(within: 5) }
    }

    /// What waits to be written waits asleep: a piece that a program does not take is given to the terminal once,
    /// and not again and again.
    @Test func whatWaitsToBeWrittenWaitsAsleep() throws {
        // Lines for a program that reads lines, and bytes without a line end for one that reads keys.
        for (program, typed) in [("echo ready; sleep 30", String(repeating: "SELECT 42;\n", count: 20_000)),
                                 ("stty raw -echo; echo ready; sleep 30", String(repeating: "x", count: 220_000))] {
            let stream = try Stream("/bin/sh", ["-c", program])
            #expect(stream.expect("ready"))
            usleep(200_000)
            stream.type(typed)
            usleep(500_000)
            let before = stream.process.piecesGiven
            usleep(1_000_000)
            let given = stream.process.piecesGiven - before
            #expect(before > 0 && before < typed.utf8.count / 256, "\(before) pieces: the terminal took all of it, nothing waits")
            #expect(given == 0, "\(given) pieces given in a second of waiting")
            stream.process.hangUp(killAfter: 0.1)
            #expect(stream.waitForEnd(within: 5) != nil)
        }
    }

    /// And at a program that reads its keys itself (as a line editor does), Ctrl-C stays the key it is, in its place
    /// among what was typed.
    @Test func controlCIsAKeyInItsPlaceForAProgramThatReadsKeys() throws {
        let stream = try Stream("/bin/sh", ["-c", "stty raw -echo; echo ready; od -An -tx1 -N 7"])
        #expect(stream.expect("ready"))
        usleep(200_000)
        stream.type("abc")
        stream.process.write([0x03])
        stream.type("def")
        #expect(stream.waitForEnd(within: 10) == .exited(0))
        #expect(stream.text(since: 0).split(whereSeparator: { $0 == " " || $0.isNewline }).suffix(7).joined(separator: " ") == "61 62 63 03 64 65 66", "\(stream.text(since: 0).debugDescription)")
    }

    /// A program that prints without end is interrupted by Ctrl-C promptly: what is typed
    /// does not wait behind what is printed.
    @Test func controlCGetsThroughWhileOutputFloods() throws {
        let stream = try Stream("/bin/sh", ["-c", "trap 'echo; echo interrupted; exit 3' INT; echo ready; while :; do echo 0123456789012345678901234567890123456789012345678901234567890123456789; done"])
        #expect(stream.expect("ready"))
        usleep(500_000)
        #expect(stream.count > 100_000, "\(stream.count) bytes in half a second: not a flood")
        let began = Date()
        stream.type("\u{03}")
        #expect(stream.waitForEnd(within: 10) == .exited(3))
        #expect(Date().timeIntervalSince(began) < 2, "Ctrl-C took \(Date().timeIntervalSince(began)) s")
        #expect(stream.text(since: max(0, stream.count - 40)).contains("interrupted"))
    }
}

// MARK: - measurements, on request

private enum Client {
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
    static let wanted = ProcessInfo.processInfo.environment["DUCKDB_APP_PERF"] == "1" && path != nil

    static func start(home: URL) throws -> Stream {
        let environment = LoginEnvironment.session(
            captured: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"], inherited: [:],
            account: .init(homeDirectory: home.path, userName: NSUserName(), shellPath: "/bin/zsh"),
            localeIdentifier: "en_US.UTF-8", appVersion: "test")
        let stream = try Stream(path!, environment: environment, directory: home.path)
        #expect(stream.expect("D ", within: 30))
        _ = stream.settle()
        return stream
    }
}

private func summary(_ values: [Double]) -> String {
    guard !values.isEmpty else { return "nothing" }
    let sorted = values.sorted()
    func at(_ fraction: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))] }
    return String(format: "median %.2f, p95 %.2f, max %.2f", at(0.5), at(0.95), sorted.last!)
}

/// DUCKDB_APP_PERF=1 swift test --filter Measurements
@Suite(.enabled(if: Client.wanted, "only with DUCKDB_APP_PERF=1 and the DuckDB client in build/duckdb"), .serialized)
struct Measurements {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("perf-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// From a key being written to the terminal until DuckDB's answer to it (its line editor
    /// draws the line again, with colours) has arrived: the first piece and the last.
    @Test func aKeyPressAtThePrompt() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let stream = try Client.start(home: home)
        let text = Array("select 42 as answer, 'text' as s, count(*) as n from range(1000) t(i) where i % 7 = 3 group by all order by 1 desc limit 10 ")
        var first: [Double] = [], last: [Double] = [], sizes: [Double] = [], pieceCounts: [Double] = []
        for index in 0..<300 {
            let mark = stream.count
            let began = Stream.now()
            stream.type(String(text[index % text.count]))
            _ = stream.settle(quiet: 0.03, within: 2)
            let pieces = stream.pieces(since: mark)
            guard let firstPiece = pieces.first, let lastPiece = pieces.last else { continue }
            first.append(firstPiece.time - began)
            last.append(lastPiece.time - began)
            sizes.append(Double(pieces.reduce(0) { $0 + $1.count }))
            pieceCounts.append(Double(pieces.count))
            if index % text.count == text.count - 1 { stream.type("\u{15}"); _ = stream.settle(quiet: 0.05, within: 2) }
        }
        print("PERF key press, DuckDB's answer: first piece after \(summary(first)) ms; last piece after \(summary(last)) ms; bytes per key \(summary(sizes)); pieces per key \(summary(pieceCounts))")
        stream.type("\u{15}.quit\r")
        _ = stream.waitForEnd(within: 10)
    }

    /// The same for a program that does nothing with a key but the terminal's own echo: what
    /// the way there and back costs by itself.
    @Test func aKeyPressEchoedByTheTerminalAlone() throws {
        let stream = try Stream("/bin/cat")
        usleep(200_000)
        var first: [Double] = []
        for _ in 0..<300 {
            let mark = stream.count
            let began = Stream.now()
            stream.type("x")
            let deadline = Date().addingTimeInterval(1)
            while stream.count == mark && Date() < deadline { usleep(200) }
            if let piece = stream.pieces(since: mark).first { first.append(piece.time - began) }
            usleep(5_000)
        }
        print("PERF key press, the terminal's echo alone: \(summary(first)) ms")
        stream.process.hangUp(killAfter: 0.2)
    }

    /// A large result: how fast it comes through when nothing draws it (what DuckDB and the
    /// terminal can do), and in what pieces.
    @Test func aLargeResult() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        // (.pager off: DuckDB shows a long result through `less` otherwise.)
        for (name, setup, query) in [
            ("200,000 rows as CSV", ".pager off\r.mode csv", "select * from range(200000);"),
            ("5,000 rows of 30 columns in a box", ".pager off\r.maxrows -1", "select " + (1...30).map { "i * \($0) as c\($0)" }.joined(separator: ", ") + " from range(5000) t(i);"),
            ("line mode, 1 MB", ".pager off\r.mode line", "select i, i * 2 as twice, 'text ' || i as words from range(22000) t(i);"),
        ] {
            let stream = try Client.start(home: home)
            stream.type(setup + "\r")
            _ = stream.settle()
            let mark = stream.count
            let began = Stream.now()
            stream.type(query + "\r")
            _ = stream.settle(quiet: 0.5, within: 120)
            let pieces = stream.pieces(since: mark)
            let bytes = pieces.reduce(0) { $0 + $1.count }
            let seconds = ((pieces.last?.time ?? began) - began) / 1000
            let sizes = pieces.map { Double($0.count) }
            print(String(format: "PERF %@: %d bytes in %.2f s = %.1f MB/s, %d pieces (bytes per piece: %@)",
                         name, bytes, seconds, Double(bytes) / 1_000_000 / max(seconds, 0.001), pieces.count, summary(sizes)))
            stream.type(".quit\r")
            _ = stream.waitForEnd(within: 10)
        }
    }

    /// Ctrl-C while DuckDB prints a result without end: how long until it is back at its prompt.
    @Test func controlCDuringALargeResult() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let stream = try Client.start(home: home)
        stream.type(".pager off\r.mode csv\r")
        _ = stream.settle()
        stream.type("select * from range(100000000);\r")
        usleep(1_000_000)
        let before = stream.count
        let began = Stream.now()
        stream.type("\u{03}")
        let after = stream.settle(quiet: 0.3, within: 30)
        let last = stream.pieces(since: before).last?.time ?? began
        print(String(format: "PERF Ctrl-C during a flood: quiet %.0f ms after the key, %d bytes later; then: %@", last - began, after - before,
                     stream.text(since: max(0, after - 60)).debugDescription))
        stream.type(".quit\r")
        _ = stream.waitForEnd(within: 10)
    }
}

// MARK: - when the window shows what has arrived

@Suite struct WhenTheWindowShowsWhatHasArrived {
    private let millisecond: UInt64 = 1_000_000
    /// (A class: the checks below call it inside #expect, which takes no mutating calls.)
    private final class Pacing {
        private var pacing = DisplayPacing()
        func outputArrived(at time: UInt64) -> Bool { pacing.outputArrived(at: time) }
        func shown() { pacing.shown() }
    }

    @Test func theAnswerToAKeyIsShownAtOnceNotASixtiethOfASecondLater() {
        let pacing = Pacing()
        #expect(pacing.outputArrived(at: 1000 * millisecond))            // the very first output
        pacing.shown()
        // The next key, 80 ms later, and the one after that.
        #expect(pacing.outputArrived(at: 1080 * millisecond))
        pacing.shown()
        #expect(pacing.outputArrived(at: 1160 * millisecond))
    }

    @Test func theRestOfTheSameAnswerDoesNotAskAgain() {
        let pacing = Pacing()
        #expect(pacing.outputArrived(at: 1000 * millisecond))
        // Two more pieces before the window has been shown: they will be in that drawing.
        #expect(!pacing.outputArrived(at: 1000 * millisecond + 70_000))
        #expect(!pacing.outputArrived(at: 1001 * millisecond))
        pacing.shown()
        // And one just after: left to the emulation's own update.
        #expect(!pacing.outputArrived(at: 1003 * millisecond))
    }

    @Test func aLargeResultIsLeftToTheEmulationsSixtyUpdatesASecond() {
        let pacing = Pacing()
        var early = 0
        var time = 1000 * millisecond
        for _ in 0..<20_000 {                    // a piece every 70 microseconds, 1.4 s of it
            if pacing.outputArrived(at: time) { early += 1 }
            if time % (2 * millisecond) < 70_000 { pacing.shown() }
            time += 70_000
        }
        #expect(early == 1)                      // its first lines, and nothing more
        // After it, a pause, and the prompt's answer to the next key is early again.
        #expect(pacing.outputArrived(at: time + 500 * millisecond))
    }

    @Test func outputThatFollowsWithinASixtiethOfASecondWaitsForTheEmulation() {
        let pacing = Pacing()
        #expect(pacing.outputArrived(at: 1000 * millisecond))
        pacing.shown()
        #expect(!pacing.outputArrived(at: 1016 * millisecond))
        #expect(!pacing.outputArrived(at: 1032 * millisecond))
        #expect(pacing.outputArrived(at: 1050 * millisecond))
    }

    @Test func aClockThatWentBackDoesNotSilenceIt() {
        let pacing = Pacing()
        #expect(pacing.outputArrived(at: 5000 * millisecond))
        pacing.shown()
        #expect(pacing.outputArrived(at: 1000 * millisecond))
    }
}
