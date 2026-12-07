// The Ask surface of a database window: its conversations as tabs. The strip is the one of
// the query tabs (Window/QueryAreaViewController.swift) and behaves as it does there: "+"
// and ⌘T for a new conversation after the selected one, ⌘W and the x close one, ⌃⇥ goes to
// the next, a drag reorders, a double click renames, a spinner while the tab's turn works
// (or waits for another conversation's), a dot when an answer came while another tab was in
// front. A tab is called by its first question. With ONE conversation there is no strip:
// the surface is the conversation and its input, as it was before there were tabs ("New
// Conversation" under the input, ⌘T and the File menu make the second one).
//
// Every conversation has a view of its own (`AskViewController`), made when its tab is first
// shown and kept: what is typed and not sent, how far it is scrolled, a question that is
// being edited and the undo history of the input stay with their tab.
import AppKit
import DuckDBEngine
import Workbench

@MainActor
final class AskAreaViewController: NSViewController, QueryTabStripDelegate {
    let strip = QueryTabStripView(.conversations)
    private let model: DatabaseWindowModel
    private let services: AskServices
    private let syntax: SQLSyntax
    private let line = WorkbenchTheme.separator()
    private let container = NSView()
    private var views: [ObjectIdentifier: AskViewController] = [:]
    /// The view of the conversation in front.
    private(set) var shown: AskViewController?
    private var underStrip: NSLayoutConstraint!
    private var atTop: NSLayoutConstraint!

    var onOpenInEditor: (String) -> Void = { _ in }
    var onShowModels: () -> Void = {}
    /// "Open…" on a start page: the app's one Open panel, for files, folders and databases.
    var onOpen: () -> Void = {}
    /// What was opened recently (the start page shows it), and opening one of them again.
    var recentPaths: () -> [String] = { [] }
    var onOpenRecent: (String) -> Void = { _ in }

    init(model: DatabaseWindowModel, services: AskServices, syntax: SQLSyntax) {
        self.model = model
        self.services = services
        self.syntax = syntax
        super.init(nibName: nil, bundle: nil)
        // Every conversation of the window asks the one assistant, in turn (one line for the app).
        model.forEveryConversation { [services] conversation in
            conversation.assistant = services.assistant
            conversation.knowledge = services.knowledge
            conversation.model = { [weak setup = services.setup] in setup?.activeModel }
            conversation.line = services.line
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        strip.delegate = self
        for sub in [container, strip, line] { root.addSubview(sub) }
        // Without the strip the conversation has the whole surface, under the toolbar too, as before.
        atTop = container.topAnchor.constraint(equalTo: root.topAnchor)
        underStrip = container.topAnchor.constraint(equalTo: line.bottomAnchor)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: QueryTabStripView.height),
            line.topAnchor.constraint(equalTo: strip.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            atTop,
        ])
        view = root
        model.onConversationsChange = { [weak self] in self?.reload() }
        reload()
    }

    var showsStrip: Bool { isViewLoaded && !strip.isHidden }

    private func controller(for conversation: AskConversationModel) -> AskViewController {
        if let known = views[ObjectIdentifier(conversation)] { return known }
        let controller = AskViewController(model: model, conversation: conversation, services: services, syntax: syntax)
        controller.onOpenInEditor = { [weak self] in self?.onOpenInEditor($0) }
        controller.onShowModels = { [weak self] in self?.onShowModels() }
        controller.onOpen = { [weak self] in self?.onOpen() }
        controller.recentPaths = { [weak self] in self?.recentPaths() ?? [] }
        controller.onOpenRecent = { [weak self] in self?.onOpenRecent($0) }
        controller.onNewConversation = { [weak self] in self?.newConversation() }
        views[ObjectIdentifier(conversation)] = controller
        return controller
    }

    /// The conversations, their order, names, working states or the selection changed.
    func reload() {
        _ = view
        let several = model.conversations.count > 1
        strip.show(model.conversations.map { QueryTabStripView.Item(title: $0.title, isRunning: $0.isRunning, isUnseen: $0.hasUnseenAnswer) }, selected: model.selectedConversation)
        if strip.isHidden == several {
            strip.isHidden = !several
            line.isHidden = !several
            atTop.isActive = !several
            underStrip.isActive = several
        }
        // Views of conversations that are gone.
        let alive = Set(model.conversations.map { ObjectIdentifier($0) })
        for id in views.keys where !alive.contains(id) { views.removeValue(forKey: id)?.retire() }
        let controller = controller(for: model.ask)
        guard controller !== shown else { return }
        let hadFocus = shown.map { old in view.window?.firstResponder.map { ($0 as? NSView)?.isDescendant(of: old.view) ?? false } ?? false } ?? false
        if let old = shown {
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        addChild(controller)
        container.addSubview(controller.view)
        controller.view.pin(to: container)
        shown = controller
        if hadFocus { controller.focus() }
    }

    func focus() { shown?.focus() }

    // MARK: the commands (the strip, the menus, the button under the input)

    func newConversation() {
        model.newConversation()
        focus()
    }

    /// False for the last conversation: the window closes instead.
    @discardableResult
    func closeSelected() -> Bool {
        guard model.closeConversation(at: model.selectedConversation) else { return false }
        focus()
        return true
    }

    func reopenClosed() {
        if model.reopenClosedConversation() != nil { focus() }
    }

    /// False when there is one conversation: nothing to go to.
    func selectNeighbour(_ step: Int) -> Bool {
        guard model.conversations.count > 1 else { return false }
        model.selectNeighbouringConversation(step)
        focus()
        return true
    }

    func beginRenaming() {
        if showsStrip { strip.beginRenaming(model.selectedConversation) }
    }

    // MARK: QueryTabStripDelegate

    func tabStrip(_ strip: QueryTabStripView, select index: Int) {
        model.selectConversation(index)
        focus()
    }
    func tabStrip(_ strip: QueryTabStripView, close index: Int) {
        model.closeConversation(at: index)
        focus()
    }
    func tabStrip(_ strip: QueryTabStripView, move source: Int, to destination: Int) { model.moveConversation(from: source, to: destination) }
    func tabStrip(_ strip: QueryTabStripView, rename index: Int, to title: String) {
        if model.conversations.indices.contains(index) { model.rename(model.conversations[index], to: title) }
    }
    func tabStripNewTab(_ strip: QueryTabStripView) { newConversation() }
    func tabStripKeep(_ strip: QueryTabStripView, index: Int) {}
}
