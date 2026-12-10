// A web server for the download tests: one file, on 127.0.0.1, on a port the system hands
// out (Network.framework; no test goes to the real network). It does what Hugging Face
// does (a redirect to where the bytes are, ranges) and what goes wrong on the way: it can
// stop in the middle and hold the connection, cut the connection, ignore ranges, refuse a
// range, answer with an error. Tests wait for what it says happened, not for time to pass.
// (The server is made with Network.framework: these tests are the Mac's. PortableDownloadTests.swift has
// what runs everywhere.)
#if canImport(Network)
import Foundation
import Network

final class DownloadServer: @unchecked Sendable {
    struct Request: Sendable {
        var path: String
        /// Names in lower case.
        var headers: [String: String]
        var range: String? { headers["range"] }
    }

    struct Plan: Sendable {
        /// The file that is served.
        var body = Data()
        /// The first address answers with a redirect to another path of this server, as Hugging Face does to its storage.
        var redirects = false
        /// `false`: a range is ignored and the whole file is sent with 200.
        var honoursRanges = true
        /// Once: the answer stops when the file is sent up to this byte, and the connection stays open.
        var stallAt: Int?
        /// Once: the connection is closed when the file is sent up to this byte.
        var dropAt: Int?
        /// Once: a request with a range is answered with 416.
        var refusesRange = false
        /// Every request is answered with this status and nothing else.
        var status: Int?
        /// What the server calls this version of the file (sent as the entity tag). A range that is asked for
        /// on the condition of another version is answered with the whole file.
        var validator: String?
    }

    enum Event: Sendable, Equatable { case stalled, dropped }

    private let lock = NSLock()
    private var plan: Plan
    private var seen: [Request] = []
    private var connections: [NWConnection] = []
    private var held: (() -> Void)?
    private let listener: NWListener
    private let queue = DispatchQueue(label: "download server")
    private let events: AsyncStream<Event>
    private let said: AsyncStream<Event>.Continuation
    private(set) var port: UInt16 = 0

    init(_ body: Data) async throws {
        plan = Plan(body: body)
        (events, said) = AsyncStream<Event>.makeStream()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let started = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: started.continuation.yield(true)
            case .failed, .cancelled: started.continuation.yield(false)
            default: break
            }
        }
        listener.start(queue: queue)
        var ready = false
        for await answer in started.stream { ready = answer; break }
        guard ready, let port = listener.port?.rawValue else { throw CocoaError(.fileReadUnknown) }
        self.port = port
    }

    func stop() {
        listener.cancel()
        for connection in lock.withLock({ connections }) { connection.forceCancel() }
        said.finish()
    }

    func set(_ change: (inout Plan) -> Void) { lock.withLock { change(&plan) } }
    /// The answer that was held goes on to its end.
    func goOn() {
        let held = lock.withLock { () -> (() -> Void)? in defer { self.held = nil }; return self.held }
        queue.async { held?() }
    }
    var requests: [Request] { lock.withLock { seen } }

    /// Returns when the server has done this (it may have already); `false`: it has not within `seconds`.
    func wait(for event: Event, seconds: Double = 120) async -> Bool {
        let events = self.events
        let waiting = Task { () -> Bool in
            for await happened in events where happened == event { return true }
            return false
        }
        let giveUp = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            waiting.cancel()
        }
        defer { giveUp.cancel() }
        return await waiting.value
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var all = soFar
            if let data { all.append(data) }
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                self.answer(connection, String(decoding: all[..<end.lowerBound], as: UTF8.self))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, all)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(path: path, headers: headers)
        // What to do with this request, decided in one go (the things that happen once are used up here).
        enum Reply { case status(Int), redirect, refuse, file(from: Int, partial: Bool) }
        let (reply, body, validator): (Reply, Data, String?) = lock.withLock {
            let (reply, body) = decide()
            return (reply, body, plan.validator)
        }
        func decide() -> (Reply, Data) {
            seen.append(request)
            if let status = plan.status { return (.status(status), plan.body) }
            if plan.redirects, !path.hasPrefix("/storage/") { return (.redirect, plan.body) }
            guard let range = request.range, let from = Int(range.dropFirst("bytes=".count).dropLast()) else { return (.file(from: 0, partial: false), plan.body) }
            if plan.refusesRange {
                plan.refusesRange = false
                return (.refuse, plan.body)
            }
            if let condition = request.headers["if-range"], condition != plan.validator.map({ "\"\($0)\"" }) { return (.file(from: 0, partial: false), plan.body) }
            return plan.honoursRanges && from <= plan.body.count ? (.file(from: from, partial: true), plan.body) : (.file(from: 0, partial: false), plan.body)
        }
        func finish(_ text: String) {
            connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
        switch reply {
        case .status(let status): finish("HTTP/1.1 \(status) Not Today\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        case .redirect: finish("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/storage\(path)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        case .refuse: finish("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(body.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        case .file(let from, let partial):
            var text = partial ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" : "HTTP/1.1 200 OK\r\n"
            if let validator { text += "ETag: \"\(validator)\"\r\n" }
            text += "Content-Type: application/octet-stream\r\nContent-Length: \(body.count - from)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] _ in self?.send(connection, body, from: from) })
        }
    }

    /// The file from this byte on, in pieces, up to where the plan says something happens.
    private func send(_ connection: NWConnection, _ body: Data, from: Int) {
        guard from < body.count else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        enum Then { case goOn, stall, drop }
        let (end, then): (Int, Then) = lock.withLock {
            var end = min(body.count, from + 16_384)
            if let at = plan.stallAt, at >= from, at <= end {
                plan.stallAt = nil
                end = at
                return (end, .stall)
            }
            if let at = plan.dropAt, at >= from, at <= end {
                plan.dropAt = nil
                end = at
                return (end, .drop)
            }
            return (end, .goOn)
        }
        connection.send(content: body.subdata(in: from..<end), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            switch then {
            case .goOn: self.send(connection, body, from: end)
            case .stall:
                self.lock.withLock { self.held = { [weak self] in self?.send(connection, body, from: end) } }
                self.said.yield(.stalled)
            case .drop:
                // The bytes are out; then the connection ends, short of what the answer promised.
                connection.cancel()
                self.said.yield(.dropped)
            }
        })
    }
}
#endif
