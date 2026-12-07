// The window's side of asking: its conversations as tabs of the Ask surface, and what joins
// them to the query tabs.
//
// A window has one conversation or several. Each is an `AskConversationModel` of its own
// (its turns, what it is about, its draft, its queue, its kept rows, its session); all of
// them are on the window's one database and ask the one model, in turn (AskTurnLine.swift).
// They behave as the query tabs do: a new one stands after the selected one and is in
// front, the last one cannot be closed (the window closes instead), a closed one can be
// brought back, they can be reordered and renamed, and they are written with the window's
// workspace (`PersistedTabs.ask`, `askTabs`, `askSelected`, `askClosed`).
import DuckDBEngine
import Foundation

extension DatabaseWindowModel {
    /// "Open in SQL Editor": an answer's statement in a new query tab, in front, to be
    /// changed and run there. Nothing runs by this (the tab's live preview may, as for any text).
    @discardableResult
    public func openInEditor(_ sql: String, title: String? = nil) -> QueryTabModel {
        newTab(text: sql, title: title)
    }

    public static let closedConversationLimit = 10

    /// Something every conversation of the window gets, the ones that are there and the ones
    /// to come (the assistant and the models, the preview policy, the line).
    public func forEveryConversation(_ setup: @escaping (AskConversationModel) -> Void) {
        conversationSetups.append(setup)
        conversations.forEach(setup)
    }

    /// What a conversation needs of its window.
    func adopt(_ conversation: AskConversationModel) {
        conversation.use(syntax: engine.syntax)
        conversation.onSave = { [weak self] in self?.scheduleSave() }
        conversation.isDatabaseSettling = { [weak self] in self?.isSettling ?? false }
        conversation.waitForDatabase = { [weak self] in await self?.waitUntilSettled() }
        conversation.onCatalogMayHaveChanged = { [weak self] in self?.refreshCatalog() }
        conversation.onTabChange = { [weak self] in self?.onConversationsChange?() }
        conversation.isInFront = conversation === ask
        for setup in conversationSetups { setup(conversation) }
    }

    private func place(_ conversation: AskConversationModel) {
        let index = min(selectedConversation + 1, conversations.count)
        conversations.insert(conversation, at: index)
        bringToFront(index)
        adopt(conversation)
        if let instance { conversation.attach(instance, syntax: engine.syntax, persistence: resultPersistence) }
        scheduleSave()
        onConversationsChange?()
    }

    private func bringToFront(_ index: Int) {
        selectedConversation = index
        for (place, conversation) in conversations.enumerated() where conversation.isInFront != (place == index) { conversation.isInFront = place == index }
    }

    /// A new conversation after the selected one, in front.
    @discardableResult
    public func newConversation() -> AskConversationModel {
        let conversation = AskConversationModel()
        place(conversation)
        return conversation
    }

    /// Closes a conversation's tab: a turn that runs is stopped, its kept rows go, its
    /// questions and answers are kept among the closed ones when there are any. Returns
    /// false for the last conversation: the window closes instead (and keeps it).
    @discardableResult
    public func closeConversation(at index: Int) -> Bool {
        guard conversations.indices.contains(index), conversations.count > 1 else { return false }
        let conversation = conversations.remove(at: index)
        conversation.cancel()
        let kept = conversation.persisted
        if !kept.isEmpty {
            closedConversations.append(kept.forReopening)
            if closedConversations.count > Self.closedConversationLimit { closedConversations.removeFirst(closedConversations.count - Self.closedConversationLimit) }
        }
        conversation.retire()
        retiringConversations.append(conversation)
        Task { [weak self, weak conversation] in
            await conversation?.waitUntilIdle()
            self?.retiringConversations.removeAll { $0 === conversation }
        }
        var selected = selectedConversation
        if selected > index || selected >= conversations.count { selected = max(0, selected - 1) }
        bringToFront(selected)
        scheduleSave()
        onConversationsChange?()
        return true
    }

    /// Brings the conversation back whose tab was closed last: its questions and answers
    /// (a turn that was stopped by the closing says so; rows are run again when asked for).
    @discardableResult
    public func reopenClosedConversation() -> AskConversationModel? {
        guard let saved = closedConversations.popLast() else { return nil }
        let conversation = AskConversationModel()
        conversation.restore(saved)
        place(conversation)
        return conversation
    }

    public func selectConversation(_ index: Int) {
        guard conversations.indices.contains(index), index != selectedConversation else { return }
        bringToFront(index)
        scheduleSave()
        onConversationsChange?()
    }

    /// ⌃⇥ and ⌃⇧⇥: the next or previous conversation, around the ends.
    public func selectNeighbouringConversation(_ step: Int) {
        let count = conversations.count
        guard count > 1 else { return }
        selectConversation(((selectedConversation + step) % count + count) % count)
    }

    /// A conversation's tab dragged to another place. `destination` is the index it has afterwards.
    public func moveConversation(from source: Int, to destination: Int) {
        guard conversations.indices.contains(source), conversations.indices.contains(destination), source != destination else { return }
        let front = ask
        conversations.insert(conversations.remove(at: source), at: destination)
        if let index = conversations.firstIndex(where: { $0 === front }) { selectedConversation = index }
        scheduleSave()
        onConversationsChange?()
    }

    /// An empty name gives the tab its first question back.
    public func rename(_ conversation: AskConversationModel, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversation.customTitle = nil
        conversation.customTitle = trimmed.isEmpty || trimmed == conversation.title ? nil : trimmed
    }

    // MARK: kept with the workspace

    /// The conversations of the last session: several tabs, or the one conversation that
    /// every build before the tabs wrote (and that one conversation is still written as).
    func restoreConversations(_ saved: PersistedTabs) {
        let states = saved.conversations
        closedConversations = saved.askClosed ?? []
        guard !states.isEmpty else { return }
        conversations = states.map { state in
            let conversation = AskConversationModel()
            conversation.restore(state)
            return conversation
        }
        selectedConversation = states.count > 1 ? min(max(0, saved.askSelected ?? 0), states.count - 1) : 0
    }

    func persistConversations(into state: inout PersistedTabs) {
        let all = conversations.map(\.persisted)
        let front = all[min(max(0, selectedConversation), all.count - 1)]
        // One conversation is written as it always was. With several, the one in front is
        // written that way too: a build from before the tabs shows it.
        state.ask = front.isEmpty ? nil : front
        if all.count > 1 {
            state.askTabs = all
            state.askSelected = selectedConversation
        }
        state.askClosed = closedConversations.isEmpty ? nil : closedConversations
    }
}
