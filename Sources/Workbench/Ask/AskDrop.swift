// A file, several files or a folder dropped on the conversation: it is looked at at once,
// without a question being typed. A file can be dragged onto the conversation and is
// investigated directly.
//
// What is dropped becomes what the conversation is about (its subjects: follow-ups mean it
// without naming it), and a turn begins whose name is what was dropped. The model is asked
// to investigate, through its ordinary read-only loop, with a first look the app has taken
// itself (AskFileFacts: kind, size, how to read it; a folder grouped), so that it does not
// have to find the file or open it to see what it is. A question that was typed and not
// sent is asked about the file instead of the default investigation. A DuckDB database
// file is attached read-only by the app itself, under a name made from the file's: the
// person dropped it, that is their word, and nothing in it can be changed that way. A
// file DuckDB cannot read is said to be what it is, without the model. While a question is
// being worked on, a drop waits and is the next turn.
import DuckDBEngine
import Foundation

public enum AskDrop {
    /// "ais-2025-06-30.csv.zst", "3 files", "the folder sea-data", "2 folders", "4 items".
    public static func heading(_ paths: [String]) -> String {
        let facts = paths.map { AskFileFacts.facts(of: $0) }
        if let one = facts.first, facts.count == 1 { return one.kind == .folder ? "the folder \(one.name)" : one.name }
        let folders = facts.filter { $0.kind == .folder }.count
        if folders == facts.count { return "\(facts.count) folders" }
        return folders == 0 ? "\(facts.count) files" : "\(facts.count) items"
    }

    /// What the model is asked when nothing was typed.
    static let investigation = """
        Investigate it and tell the person what it is. Work from the Files block above; do not list or open the file again to find out what it is.
        - Run the ONE summary statement the Files block gives (SELECT column_name, column_type, min, max, approx_unique, null_percentage, count FROM (SUMMARIZE ...)) and a small sample of rows (LIMIT 10); cite the sample. For several files of one kind: one summary over their pattern.
        - Read everything else from that summary, without more queries: how many rows (count), the period the data covers (min and max of a date or time column), columns that are mostly NULL or have one single value. Do not run count(*), min/max or DISTINCT queries after it.
        - When the summary is of the first rows only (a large file), say so and say "at least" for the rows; count all of them only if asked.
        - Anything odd: columns that are mostly NULL, a column with one single value, mixed formats in a column, a header that looks wrong.
        - For a folder: what kinds of file are in it, and look into ONE file of the main kind. For an attached database: its tables with their sizes, and what they seem to hold.
        Keep it short. End your answer with a line that says exactly "Next questions:" and under it two or three short questions the person could ask next about this data, one per line, each beginning with "- ".
        """

    /// The instruction for a drop: the files as the app sees them, then the question that was typed, or the investigation.
    static func instruction(heading: String, block: String, notes: [String], question: String?) -> String {
        var parts = ["The person dropped \(heading) on the window."]
        if !block.isEmpty { parts.append(block) }
        parts += notes
        if let question, !question.isEmpty {
            parts.append("They ask about it: \(question)")
        } else {
            parts.append(investigation)
        }
        return parts.joined(separator: "\n\n")
    }

    /// The questions a model offered at the end of its answer are taken out of it and kept
    /// with the turn; a drop's answer without any gets the app's own.
    static func takeSuggestions(_ turn: inout AskTurn) {
        var lines = turn.answer.components(separatedBy: "\n")
        if let start = lines.lastIndex(where: { $0.range(of: "^\\s*\\**(next|suggested|follow[- ]up) questions\\**:?\\**\\s*$", options: [.regularExpression, .caseInsensitive]) != nil }) {
            let found = lines[(start + 1)...].compactMap { line -> String? in
                let text = line.replacingOccurrences(of: "^\\s*([-*•]|\\d+[.)])\\s+", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                return text.isEmpty || text == line.trimmingCharacters(in: .whitespaces) && !text.hasSuffix("?") ? nil : text
            }
            if !found.isEmpty {
                turn.suggestions = Array(found.prefix(3))
                lines.removeSubrange(start...)
                while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
                turn.answer = lines.joined(separator: "\n")
            }
        }
        if turn.suggestions == nil, let dropped = turn.dropped, turn.state == .finished || turn.state == .running, !turn.answer.isEmpty {
            let kinds = dropped.map { AskFileFacts.facts(of: $0).kind }
            turn.suggestions = kinds.contains(.database) ? ["How do the tables relate?", "Which table is the largest?", "Show a few rows of each table"]
                : kinds.contains(.folder) ? ["What is in the largest file?", "Do all the files have the same columns?", "How many rows are there in all of them?"]
                : ["Which columns have missing values?", "What are the most common values in each column?", "Is there anything odd in this data?"]
        }
    }

    /// A name for a database made from its file's: letters, digits and underscores, not beginning with a digit, not one that is taken.
    static func attachName(for path: String, taken: Set<String>) -> String {
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var name = String(base.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "_" })
        if name.isEmpty || name.first!.isNumber { name = "db_" + name }
        var candidate = name, number = 2
        while taken.contains(candidate.lowercased()) { candidate = "\(name)_\(number)"; number += 1 }
        return candidate
    }
}

public extension AskSubject {
    var facts: AskFileFacts { AskFileFacts.facts(of: path) }
    /// What the chip says after the name: "CSV · 1.2 MB", "folder · 14 files", "not found".
    var chipDetail: String {
        let facts = facts
        guard facts.exists else { return "not found" }
        switch facts.kind {
        case .folder: return "folder · \(facts.fileCount) \(facts.fileCount == 1 ? "file" : "files")"
        case .csv, .parquet, .json: return "\(facts.kind == .csv ? "CSV" : facts.kind == .json ? "JSON" : "Parquet")\(facts.compression.map { " (\($0))" } ?? "") · \(ByteCount.text(facts.bytes))"
        case .excel: return "Excel · \(ByteCount.text(facts.bytes))"
        case .database: return "DuckDB database · \(ByteCount.text(facts.bytes))"
        case .archive:
            let form = (path as NSString).pathExtension.lowercased()
            return facts.unpacked == nil ? "\(form) · \(ByteCount.text(facts.bytes))" : "\(form) · \(facts.fileCount) \(facts.fileCount == 1 ? "file" : "files") · unpacked"
        case .sql, .text: return "text · \(ByteCount.text(facts.bytes))"
        case .unknown: return ByteCount.text(facts.bytes)
        }
    }
}

public extension AskConversationModel {
    /// Something was dropped on the conversation. It becomes what the conversation is about
    /// and a turn begins at once; while a question is being worked on it waits its turn.
    /// `question`: what was typed and not sent, asked about the file instead of the investigation.
    @discardableResult
    func investigate(_ urls: [URL], question: String? = nil, unpackingAnyway anyway: Bool = false) -> UUID? {
        let paths = urls.map { $0.standardizedFileURL.path }.filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return nil }
        guard !mustWait else {
            enqueue(text: question, dropped: paths)
            return nil
        }
        return investigateNow(paths, question: question, unpackingAnyway: anyway)
    }

    /// The turn of a drop begins (nothing is running). `showsQuestion`: the turn is called by
    /// what was dropped and, under it, the question as the person wrote it (the queue's turn).
    @discardableResult
    internal func investigateNow(_ paths: [String], question: String?, unpackingAnyway anyway: Bool = false, showsQuestion: Bool = false) -> UUID? {
        guard !paths.isEmpty, !isRunning else { return nil }
        setSubjects(paths.map { AskSubject(path: $0) })
        // They become views (AskFileViews.swift): the SQL editor lists them, and the model reads them by their names. The turn waits for them.
        makeFileViews(for: paths)
        let heading = AskDrop.heading(paths)
        let typed = question.map { AskSQL.scrubbed($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
        let home = homeDirectory
        // What is asked when the turn is asked again, and until the files have been looked at.
        let first = AskDrop.instruction(heading: heading, block: "", notes: [], question: typed)
        let shown = showsQuestion ? [heading, typed].compactMap { $0 }.joined(separator: "\n") : heading
        return begin(first, heading: shown, dropped: paths) { [weak self] id in
            guard let self else { return .done(answer: "", failed: true) }
            var notes: [String] = []
            // An archive is unpacked first, by the app, into its own folder; then it is a folder like any other.
            for archive in paths where AskArchive.isArchive(archive) {
                let name = (archive as NSString).lastPathComponent
                self.progressForDrop("Unpacking \(name)…")
                let root = AskFileFacts.archiveRoot
                // (Stop reaches the tool that unpacks: the turn that is stopped does not go on unpacking.)
                let stop = Flag()
                let outcome: Result<AskArchive.Unpacked, Error> = await withTaskCancellationHandler {
                    await Task.detached { Result { try AskArchive.unpack(archive, root: root, anyway: anyway, isCancelled: { stop.isSet }) } }.value
                } onCancel: { stop.set() }
                if case .failure(let error) = outcome {
                    let failure = error as? AskArchive.Failure
                    // (Stopped by the person: the turn ends as a stopped one, where what was prepared is taken.)
                    if case .stopped = failure, Task.isCancelled { return .ask("") }
                    let words = failure?.words(name: name) ?? error.localizedDescription
                    if case .overLimit = failure { self.offerUnpacking(of: name, in: id) }
                    if paths.count == 1 { return .done(answer: words, failed: false) }
                    notes.append(words)
                }
            }
            self.onChange?(.subjects)
            // (What an archive held is there now: its files' views.)
            if paths.contains(where: AskArchive.isArchive) { self.makeFileViews(for: paths) }
            await self.waitForFileViews()
            let facts = paths.map { AskFileFacts.facts(of: $0, home: home) }
            // The app's own first step: what it sees without reading, in the turn's log as well.
            let block = AskFileFacts.block(for: paths, home: home, views: await self.fileViewNames())
            self.noteFirstLook(block, in: id)
            for database in facts where database.kind == .database {
                switch await self.attachDropped(database.path) {
                case .attached(let name, let tables): notes.append("The database file \(database.name) has been attached read-only as \(AskSQL.identifier(name)) (\(tables) \(tables == 1 ? "table" : "tables")): its tables are listed with the others, with \(AskSQL.identifier(name)). before their names.")
                case .failed(let why):
                    if facts.count == 1 { return .done(answer: "\(database.name) could not be opened as a DuckDB database: \(why)", failed: true) }
                    notes.append("\(database.name) could not be opened as a DuckDB database: \(why)")
                }
            }
            // Nothing DuckDB reads: said as what it is, without the model.
            let readable = facts.filter { $0.kind != .unknown && ($0.kind != .archive || $0.unpacked != nil) && ($0.kind != .folder || $0.fileCount > 0) }
            if readable.isEmpty {
                let said = facts.map { fact in
                    fact.kind == .folder ? "The folder \(fact.name) is empty." : "\(fact.name) is \(fact.kindWords), \(ByteCount.text(fact.bytes)). \(AppNameForAsk.name) reads CSV, Parquet, JSON and Excel files, its own databases, and folders of them."
                }
                return .done(answer: said.joined(separator: "\n\n"), failed: false)
            }
            return .ask(AskDrop.instruction(heading: heading, block: block, notes: notes, question: typed))
        }
    }

    /// "Unpack <name> anyway", the line under the words about an archive that is over the limits.
    static func unpackAnyway(_ name: String) -> String { "Unpack \(name) anyway" }

    /// A line under an answer was clicked. One that unpacks an archive does that; any other is a question.
    func askSuggestion(_ text: String, of turn: AskTurn) {
        if let dropped = turn.dropped, dropped.contains(where: { AskConversationModel.unpackAnyway(($0 as NSString).lastPathComponent) == text }) {
            investigateNow(dropped.filter { FileManager.default.fileExists(atPath: $0) }, question: nil, unpackingAnyway: true)
        } else {
            ask(text)
        }
    }

}

/// (The app's name is the Assistant contract's to say; Workbench has it from there.)
enum AppNameForAsk {
    static var name: String { "DuckDB" }
}

/// What the chips of a conversation's files say, for a while: the chips are made again with every key that is
/// typed, and a look at a folder walks all of it (measured: 9 ms for a thousand files, 140 ms for twenty thousand).
@MainActor
public final class AskChipDetails {
    private var known: [String: (detail: String, at: Date)] = [:]
    private let keeps: TimeInterval
    private let look: (AskSubject) -> String

    /// - Parameter keeps: the seconds a detail is good for before the disk is looked at again.
    public init(keeps: TimeInterval = 5, look: @escaping (AskSubject) -> String = { $0.chipDetail }) {
        self.keeps = keeps
        self.look = look
    }

    public func detail(of subject: AskSubject, now: Date = Date()) -> String {
        if let there = known[subject.path], now.timeIntervalSince(there.at) < keeps, now >= there.at { return there.detail }
        let detail = look(subject)
        known[subject.path] = (detail, now)
        return detail
    }

    /// The subjects there are now: what the others said is let go of.
    public func keep(only subjects: [AskSubject]) {
        let paths = Set(subjects.map(\.path))
        known = known.filter { paths.contains($0.key) }
    }
}
