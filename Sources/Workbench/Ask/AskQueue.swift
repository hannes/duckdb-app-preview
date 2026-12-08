// What is sent while a question is being worked on. Messages can be sent while the model
// is still working: they are queued, and when it is ready all queued messages are taken
// together for the next turn.
//
// There is ONE queue, of texts and of drops, in the order they came (`AskConversationModel.queue`).
// When the turn that is running ends by itself (finished, failed, capped), everything in it
// becomes ONE next turn: the texts in order, one to a line, are its question; what was
// dropped is what that turn is about. Until then each item can be taken out again.
//
// Stop ends the running turn and sends nothing: the queue stays as it is, held, until the
// person sends it (`sendQueued`: Return on an empty input, or "Send" by the list) or removes
// it. A question asked meanwhile is asked by itself and leaves a held queue alone; one that
// is sent while that question is being worked on joins the queue and lets all of it go at
// the turn's end. A queue that exists at quit is kept with the conversation and comes back
// held: nothing is sent at launch.
import Foundation

public extension AskConversationModel {
    /// A turn is running, or the queue is about to become one: what is sent now waits.
    internal var mustWait: Bool { isRunning || queueTask != nil }

    /// The queue is held: it waits for the person to send it, not for a turn to end.
    var queueWaitsForThePerson: Bool { !queue.isEmpty && (queueIsHeld || wasStopped || !mustWait) }

    /// How many drops wait for the question that is being worked on.
    var queuedDrops: Int { queue.filter { $0.dropped != nil }.count }

    internal func enqueue(text: String?, dropped: [String]?) {
        let typed = text.map { AskSQL.scrubbed($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
        guard typed != nil || !(dropped ?? []).isEmpty else { return }
        queue.append(AskQueued(text: typed, dropped: dropped))
        // (After a Stop nothing goes by itself, not even what is sent before the turn has wound down.)
        if !wasStopped { queueIsHeld = false }
        if typed != nil { draft = "" }
        queueChanged()
    }

    /// One of the things that wait is taken out before it is sent.
    func removeQueued(_ id: UUID) {
        guard queue.contains(where: { $0.id == id }) else { return }
        queue.removeAll { $0.id == id }
        if queue.isEmpty { queueIsHeld = false }
        queueChanged()
    }

    /// Everything that waits becomes one turn, now: the texts in order as its question, what
    /// was dropped as what it is about. `nil` while a turn is running, or when nothing waits.
    @discardableResult
    func sendQueued() -> UUID? {
        guard !isRunning, !queue.isEmpty else { return nil }
        let items = queue
        queue = []
        queueIsHeld = false
        queueChanged()
        let question = items.compactMap(\.text).joined(separator: "\n")
        var paths: [String] = []
        for path in items.flatMap({ $0.dropped ?? [] }) where !paths.contains(path) && FileManager.default.fileExists(atPath: path) { paths.append(path) }
        if paths.isEmpty { return begin(question) }
        return investigateNow(paths, question: question.isEmpty ? nil : question, showsQuestion: true)
    }

    /// The turn that was running is over (`isRunning` went to false).
    internal func turnEnded() {
        if wasStopped {
            wasStopped = false
            queueIsHeld = !queue.isEmpty
            if queueIsHeld { onChange?(.queue) }
            return
        }
        guard !queue.isEmpty, !queueIsHeld, queueTask == nil else { return }
        // (A moment later: the turn that ended is still putting its last things away.)
        queueTask = Task { @MainActor [weak self] in
            self?.queueTask = nil
            // (Not for a conversation whose tab was closed meanwhile: it asks nothing any more.)
            guard !Task.isCancelled else { return }
            self?.sendQueued()
        }
    }

    private func queueChanged() {
        onChange?(.queue)
        onSave?()
    }
}
