// How asking sits in a database window. The window's two MODES stay what they are (the
// editor's side, which holds the database, and the terminal, which is handed the file); the
// editor's side now has two SURFACES, Ask and SQL, on the same open database. The switch in
// the toolbar shows all three: Ask | SQL | Terminal.
import AppKit
import Assistant
import DuckDBEngine
import Workbench

/// The editor's side of a window: the SQL editor with its results, and the conversation
/// over it. Both are in the window all the time (the editor's dividers are laid out whether
/// it shows or not); one of them is hidden.
@MainActor
final class SurfaceContainerViewController: NSViewController {
    let editor: NSViewController
    /// The conversations as tabs (AskAreaViewController.swift), and the view of the one in front.
    let askArea: AskAreaViewController?
    var ask: AskViewController? { askArea?.shown }
    let services: AskServices
    private(set) var surface = WorkSurface.sql
    /// The person (or a saved state) has said which surface: a model that becomes ready later does not move the window.
    private var decided = false
    private let offer = NSVisualEffectView()
    private let offerLabel = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private var offerHeight: NSLayoutConstraint!
    private var token: UUID?
    var onChange: () -> Void = {}
    var onShowModels: () -> Void = {}

    init(editor: NSViewController, model: DatabaseWindowModel, services: AskServices, syntax: SQLSyntax) {
        self.editor = editor
        self.services = services
        askArea = services.isAvailable ? AskAreaViewController(model: model, services: services, syntax: syntax) : nil
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    var hasAsk: Bool { askArea != nil }

    override func loadView() {
        let root = NSView()
        addChild(editor)
        editor.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(editor.view)
        // The quiet offer of a model, over the SQL editor of a window that has none.
        offer.material = .headerView
        offer.blendingMode = .withinWindow
        offer.translatesAutoresizingMaskIntoConstraints = false
        let get = AskTheme.smallButton("Get a Model…", target: self, action: #selector(getModel(_:)))
        let close = NSButton(image: WorkbenchTheme.symbol("xmark", "Not now", size: 9, weight: .semibold), target: self, action: #selector(dismissOffer(_:)))
        close.isBordered = false
        close.contentTintColor = .tertiaryLabelColor
        close.toolTip = "Not now"
        let row = AskTheme.stack([offerLabel, get, close], vertical: false, spacing: 10, alignment: .centerY)
        offer.addSubview(row)
        root.addSubview(offer)
        offerHeight = offer.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            offer.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            offer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            offer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            offerHeight,
            row.centerYAnchor.constraint(equalTo: offer.centerYAnchor),
            row.leadingAnchor.constraint(equalTo: offer.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(lessThanOrEqualTo: offer.trailingAnchor, constant: -10),
            editor.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            editor.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            editor.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        editorTop = editor.view.topAnchor.constraint(equalTo: root.topAnchor)
        editorUnderOffer = editor.view.topAnchor.constraint(equalTo: offer.bottomAnchor)
        editorTop.isActive = true
        offer.isHidden = true
        if let askArea {
            addChild(askArea)
            askArea.view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(askArea.view)
            askArea.view.pin(to: root)
            askArea.view.isHidden = true
            askArea.onShowModels = { [weak self] in self?.onShowModels() }
        }
        view = root
        token = services.setup?.observe { [weak self] in self?.modelsChanged() }
    }
    private var editorTop: NSLayoutConstraint!
    private var editorUnderOffer: NSLayoutConstraint!

    /// What a window starts with: what it showed last, else by whether a model is ready
    /// (found out a moment after launch: until then a new window is the SQL editor).
    func showInitial(saved: String?) {
        _ = view
        guard hasAsk else { return }
        decided = saved != nil || services.setup?.isLoaded == true
        apply(WorkSurface.initial(saved: saved, modelReady: services.opensNewWindowsAsking && services.setup?.activeModel != nil))
    }

    /// The person chose.
    func show(_ new: WorkSurface) {
        decided = true
        apply(new)
    }

    private func apply(_ new: WorkSurface) {
        _ = view
        surface = hasAsk ? new : .sql
        askArea?.view.isHidden = surface != .ask
        editor.view.isHidden = surface == .ask
        reviewOffer()
        onChange()
    }

    private func modelsChanged() {
        if !decided, services.setup?.isLoaded == true {
            decided = true
            if services.opensNewWindowsAsking, services.setup?.activeModel != nil, surface != .ask { apply(.ask) }
        }
        reviewOffer()
    }

    private func reviewOffer() {
        let row = surface == .sql ? services.setup?.offer : nil
        let shows = row != nil
        if let row { offerLabel.stringValue = "\(AppName.display) can answer questions about your data with a model on this Mac (\(row.entry.name), \(ByteText.size(row.entry.downloadBytes)))." }
        guard shows == offer.isHidden else { return }
        offer.isHidden = !shows
        offerHeight.constant = shows ? 30 : 0
        editorTop.isActive = !shows
        editorUnderOffer.isActive = shows
    }
    var showsOfferForShots: Bool { !offer.isHidden }

    @objc private func getModel(_ sender: Any?) { onShowModels() }
    @objc private func dismissOffer(_ sender: Any?) { services.setup?.dismissOffer() }

    func focus() { if surface == .ask { askArea?.focus() } }

    // MARK: the switch: Ask | SQL | Terminal

    /// Makes a mode switch one of three segments (it was made with the two modes).
    func configure(_ control: NSSegmentedControl) {
        guard hasAsk else { return }
        let small = control.controlSize == .small
        control.segmentCount = 3
        let segments: [(String, String, String)] = [
            ("bubble.left.and.text.bubble.right", "Ask", "Ask: questions about your data in plain language"),
            (WindowChrome.switchSymbol(for: .editor), "SQL", "SQL: the editor, queries with their results"),
            (WindowChrome.switchSymbol(for: .terminal), "Terminal", "Terminal: the DuckDB command line client"),
        ]
        for (index, segment) in segments.enumerated() {
            control.setImage(WorkbenchTheme.symbol(segment.0, segment.1, size: small ? 11 : 13), forSegment: index)
            control.setToolTip(segment.2, forSegment: index)
            control.setWidth(small ? 30 : 36, forSegment: index)
        }
    }

    /// The segment for where the window is (or is going).
    func segment(for mode: WindowMode) -> Int {
        guard hasAsk else { return WindowMode.allCases.firstIndex(of: mode) ?? 0 }
        return mode == .terminal ? 2 : (surface == .ask ? 0 : 1)
    }

    /// What a click on a segment asks for: the mode, and the surface when it is the editor's side.
    func choice(forSegment index: Int) -> (mode: WindowMode, surface: WorkSurface?) {
        guard hasAsk else { return (WindowMode.allCases[min(max(0, index), WindowMode.allCases.count - 1)], nil) }
        switch index {
        case 0: return (.editor, .ask)
        case 1: return (.editor, .sql)
        default: return (.terminal, nil)
        }
    }
}

extension DatabaseWindowController {
    /// What the conversation needs of the window (called once, when the window is made).
    func wireSurfaces() {
        let policy = environmentSettings.previewPolicy
        model.forEveryConversation { $0.basePolicy = policy }
        surfaces.onShowModels = { [weak self] in self?.showModels() }
        surfaces.askArea?.onOpenInEditor = { [weak self] sql in self?.openInSQLEditor(sql) }
        surfaces.askArea?.onOpen = { [weak self] in self?.onOpenFiles?() }
    }

    /// The Ask surface is what the window shows: ⌘T, ⌘W, ⌃⇥ and the tab commands of the
    /// menus are about its conversations, not about the query tabs.
    var isAsking: Bool { machine.mode == .editor && !machine.isSwitching && surfaces.hasAsk && surfaces.surface == .ask }

    /// There are models to list (an assistant is plugged in), the window is not in the
    /// terminal's hands and has no sheet up.
    var canShowModels: Bool {
        surfaces.services.setup != nil && machine.mode == .editor && !machine.isSwitching && window.attachedSheet == nil
    }

    /// The list of models as a sheet on this window.
    func showModels() {
        guard let setup = surfaces.services.setup, window.attachedSheet == nil, let host = window.contentViewController else { return }
        // (The files are looked at again: one that was taken away or put there while the app ran is said as it is.)
        Task { await setup.reload() }
        let models = ModelsViewController(setup: setup)
        models.onDone = { [weak host, weak models] in
            guard let models else { return }
            models.detach()
            host?.dismiss(models)
        }
        host.presentAsSheet(models)
    }

    /// "Open in SQL Editor" from an answer: the statement in a new query tab, the editor in front.
    func openInSQLEditor(_ sql: String) {
        model.openInEditor(sql)
        surfaces.show(.sql)
        queryArea.editor?.focus()
    }
}
