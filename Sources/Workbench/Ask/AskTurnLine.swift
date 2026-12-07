// Whose turn it is to ask the model. The conversations of a window are tabs, the windows of
// the app share one assistant, and the model behind it answers one request at a time (the
// helper runs with one slot). Two turns sent to it at once would both be taken, and the
// second would spend its time limit waiting inside the helper while the first one's
// generations pushed its prompt out of the helper's cache. So turns stand in ONE line, in
// the order they were asked: the first has the model until it has ended (finished, failed,
// stopped), the others say that they wait and can be stopped while they do.
import Foundation

@MainActor
public final class AskTurnLine {
    private var holder: UUID?
    private var waiting: [(id: UUID, resume: CheckedContinuation<Bool, Never>)] = []

    public nonisolated init() {}

    /// A turn has the model.
    public var isBusy: Bool { holder != nil }
    /// How many turns wait behind it.
    public var waitingCount: Int { waiting.count }

    /// Returns when it is this turn's turn (true), or when it left the line while it waited
    /// (false). `onWait` is called when it has to wait, before it does.
    public func enter(_ id: UUID, onWait: () -> Void = {}) async -> Bool {
        guard holder != nil else {
            holder = id
            return true
        }
        onWait()
        return await withCheckedContinuation { waiting.append((id, $0)) }
    }

    /// The turn is over, or no longer wants its place. The next in line goes on. Leaving
    /// twice, or without having entered, does nothing.
    public func leave(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).resume.resume(returning: false)
            return
        }
        guard holder == id else { return }
        holder = nil
        guard !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        holder = next.id
        next.resume.resume(returning: true)
    }
}
