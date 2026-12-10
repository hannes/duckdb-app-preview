// Getting and choosing a model: the offer in an Ask window that has none (the model for
// this Mac, with its size and licence, and the download once it runs), and the list of all
// models (the set-up sheet of a window, and the Models pane of the settings).
import AppKit
import Assistant
import UniformTypeIdentifiers
import Workbench

/// The controls of one model, by its state: Download, Pause, Resume, Try Again, Use, Delete.
@MainActor
final class ModelRowView: NSView {
    private let setup: ModelSetupModel
    private(set) var row: ModelSetupModel.Row
    private let name = WorkbenchTheme.label(size: 14, weight: .semibold)
    private let badge = WorkbenchTheme.label("Recommended for this Mac", size: 11, weight: .medium, color: .controlAccentColor)
    private let summary = WorkbenchTheme.label(size: 12.5, color: .secondaryLabelColor)
    private let facts = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private let origin = WorkbenchTheme.label(size: 12, color: .tertiaryLabelColor)
    private let status = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private let bar = WorkbenchTheme.progress("Download of the model")
    private lazy var primary = NSButton(title: "", target: self, action: #selector(primaryAction(_:)))
    private lazy var secondary = NSButton(title: "", target: self, action: #selector(secondaryAction(_:)))
    private let prominent: Bool

    /// - Parameter prominent: the offer of the first run (a default button); in the list, plain ones.
    init(_ row: ModelSetupModel.Row, setup: ModelSetupModel, prominent: Bool = false) {
        self.row = row
        self.setup = setup
        self.prominent = prominent
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        bar.translatesAutoresizingMaskIntoConstraints = false
        summary.lineBreakMode = .byWordWrapping
        summary.maximumNumberOfLines = 2
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 3
        origin.lineBreakMode = .byWordWrapping
        origin.maximumNumberOfLines = 3
        // (The sizes fit on one line; should a publisher's name ever be long, they go on to a second instead of being cut.)
        facts.lineBreakMode = .byWordWrapping
        facts.maximumNumberOfLines = 2
        // (Bytes counted up do not make the line jiggle.)
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        for button in [primary, secondary] { button.bezelStyle = .rounded; button.controlSize = prominent ? .large : .regular }
        let heading = AskTheme.stack([name, badge], vertical: false, spacing: 8)
        // In the list the two buttons stand one over the other: side by side they took the room of the line of facts.
        let buttons = prominent ? AskTheme.stack([primary, secondary], vertical: false, spacing: 8, alignment: .centerY)
            : AskTheme.stack([primary, secondary], spacing: 6, alignment: .trailing)
        for button in [primary, secondary] { button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let text = AskTheme.stack([heading, summary, facts, origin, bar, status], spacing: 4)
        let all = prominent ? AskTheme.stack([text, buttons], spacing: 12) : AskTheme.stack([text, buttons], vertical: false, spacing: 16, alignment: .centerY)
        addSubview(all)
        all.pin(to: self)
        text.setContentHuggingPriority(.init(200), for: .horizontal)
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        bar.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        update(row)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// In the list the button is as wide as the others ("Cancel", said whole to VoiceOver and in its tip): the long
    /// title took its width from the line of sizes, which went on to a second line beside it.
    private var cancelTitle: String {
        guard !prominent else { return "Cancel Download" }
        secondary.setAccessibilityLabel("Cancel Download")
        secondary.toolTip = "Cancel the download and remove what has arrived"
        return "Cancel"
    }

    /// For checks: the line of sizes stands on one line in the room it has, also with `text` in its place (the
    /// sizes of the largest model).
    func factsFitOneLineForChecks(_ text: String? = nil) -> Bool {
        layoutSubtreeIfNeeded()
        let width = ((text ?? facts.stringValue) as NSString).size(withAttributes: [.font: facts.font as Any]).width
        // (The label is as wide as its words; the room it has is the column of the row's words.)
        return width.rounded(.up) <= (facts.superview?.frame.width ?? 0) && facts.frame.height < 1.5 * (facts.font?.pointSize ?? 12) + 6
    }
    var factsForChecks: String { facts.stringValue }

    func update(_ new: ModelSetupModel.Row) {
        row = new
        name.stringValue = row.entry.name
        badge.isHidden = !row.isRecommended
        summary.stringValue = row.entry.summary
        summary.isHidden = row.entry.summary.isEmpty
        facts.stringValue = row.entry.publisher + " · " + row.facts
        origin.stringValue = row.terms
        status.stringValue = row.status
        status.isHidden = row.status.isEmpty
        var isFailure = false
        if case .failed = row.state { isFailure = true }
        status.textColor = isFailure || !row.fits ? .systemRed : .secondaryLabelColor
        bar.isHidden = true
        secondary.isHidden = true
        secondary.setAccessibilityLabel(nil)
        secondary.toolTip = nil
        primary.isHidden = false
        primary.isEnabled = true
        primary.keyEquivalent = ""
        switch row.state {
        case .notDownloaded:
            primary.title = "Download"
            primary.isEnabled = row.fits
            if prominent { primary.keyEquivalent = "\r" }
        case .downloading(_, _, let paused):
            bar.isHidden = false
            bar.isIndeterminate = false
            bar.doubleValue = row.state.fraction ?? 0
            primary.title = paused ? "Resume" : "Pause"
            // (A model that cannot run here: what is here of it can be given up, not gone on with.)
            primary.isHidden = paused && !row.canDownload
            // Cancel removes what arrived; Pause keeps it.
            secondary.title = cancelTitle
            secondary.isHidden = false
        case .verifying:
            bar.isHidden = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            primary.isHidden = true
        case .ready:
            primary.title = "Use"
            primary.isHidden = row.isChosen || !row.fits
            secondary.title = "Delete"
            secondary.isHidden = false
        case .failed(_, let received):
            primary.title = received > 0 ? "Resume" : "Try Again"
            primary.isHidden = !row.canDownload
            // What is kept for a resume can be given up.
            secondary.title = cancelTitle
            secondary.isHidden = received == 0
        }
    }

    @objc private func primaryAction(_ sender: Any?) {
        switch row.state {
        case .notDownloaded, .failed: setup.download(row.id)
        case .downloading(_, _, let paused): if paused { setup.download(row.id) } else { setup.pause(row.id) }
        case .ready: setup.choose(row.id)
        case .verifying: break
        }
    }

    @objc private func secondaryAction(_ sender: Any?) {
        Task { await setup.delete(row.id) }
    }
}

/// The offer where the conversation would be, while no model is ready.
@MainActor
final class ModelOfferView: NSView {
    private let setup: ModelSetupModel
    private let showAll: () -> Void
    private var rowView: ModelRowView?
    private let card = CardView()
    private let holder = AskTheme.stack(spacing: 10)

    init(setup: ModelSetupModel, showAll: @escaping () -> Void) {
        self.setup = setup
        self.showAll = showAll
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        card.pin(to: self)
        card.addSubview(holder)
        holder.pin(to: card, insets: NSEdgeInsets(top: 16, left: 18, bottom: 14, right: 18))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func others(_ sender: Any?) { showAll() }

    /// The model that is on its way, else the one recommended for this Mac.
    func refresh() {
        let row = setup.downloading ?? setup.rows.first { if case .downloading = $0.state { return true } else if case .failed = $0.state { return true } else { return false } }
            ?? setup.recommended
        if let row, let rowView, rowView.row.id == row.id {
            rowView.update(row)
            return
        }
        for view in holder.arrangedSubviews { holder.removeArrangedSubview(view); view.removeFromSuperview() }
        rowView = nil
        guard let row else {
            let note = AskTheme.label(AskTheme.attributed([.text(setup.smallMacNote ?? "Looking for models…")], size: 13, color: .secondaryLabelColor), selectable: false)
            holder.addArrangedSubview(note)
            note.widthAnchor.constraint(equalTo: holder.widthAnchor).isActive = true
            if setup.isLoaded { holder.addArrangedSubview(AskTheme.smallButton("All Models…", target: self, action: #selector(others(_:)))) }
            return
        }
        let view = ModelRowView(row, setup: setup, prominent: true)
        rowView = view
        holder.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: holder.widthAnchor).isActive = true
        let foot = AskTheme.stack([WorkbenchTheme.label(setup.memoryLine, size: 11.5, color: .tertiaryLabelColor),
                                   AskTheme.smallButton("Other Models…", target: self, action: #selector(others(_:)))], vertical: false, spacing: 10, alignment: .centerY)
        holder.addArrangedSubview(foot)
    }
}

/// All models: what each needs, where it is, which one answers. A sheet on a window, and
/// the Models pane of the settings.
@MainActor
final class ModelsViewController: NSViewController {
    private let setup: ModelSetupModel
    private let list = AskTheme.stack(spacing: 0)
    private var rows: [String: ModelRowView] = [:]
    private var order: [String] = []
    private let memory = WorkbenchTheme.label(size: 12, color: .secondaryLabelColor)
    private let message = WorkbenchTheme.label(size: 12, color: .systemRed)
    private var saidProblem = false
    /// As a sheet: a Done button that ends it.
    var onDone: (() -> Void)?
    private var token: UUID?

    init(setup: ModelSetupModel) {
        self.setup = setup
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = WorkbenchTheme.label("Models", size: 17, weight: .semibold)
        let about = AskTheme.label(AskTheme.attributed([.text("\(AppName.display) answers with a model that runs on this Mac. Nothing you ask and nothing in your data is sent anywhere. A larger model answers better and needs more memory.")],
                                                       size: 12.5, color: .secondaryLabelColor), selectable: false)
        let importButton = NSButton(title: "Import a Model File…", target: self, action: #selector(importFile(_:)))
        importButton.bezelStyle = .rounded
        let done = NSButton(title: "Done", target: self, action: #selector(finish(_:)))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.isHidden = onDone == nil
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        // (As a sheet; in the Settings window the pane has its own.)
        let help = HelpButton(.models)
        help.isHidden = onDone == nil
        let foot = AskTheme.stack([importButton, memory, spacer, help, done], vertical: false, spacing: 12, alignment: .centerY)
        message.isHidden = true
        let stack = AskTheme.stack([title, about, list, message, foot], spacing: 12)
        let root = NSView()
        root.addSubview(stack)
        stack.pin(to: root, insets: NSEdgeInsets(top: 20, left: 22, bottom: 18, right: 22))
        for view in [about, list, foot] as [NSView] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        root.widthAnchor.constraint(equalToConstant: 620).isActive = true
        view = root
        token = setup.observe { [weak self] in self?.refresh() }
        refresh()
    }

    /// The sheet is gone.
    func detach() { if let token { setup.stopObserving(token) } }

    private func refresh() {
        memory.stringValue = setup.memoryLine
        // Why a model could not be removed stands where a file that could not be imported is said.
        if let problem = setup.problem {
            message.stringValue = problem
            message.isHidden = false
            saidProblem = true
        } else if saidProblem {
            message.isHidden = true
            saidProblem = false
        }
        let ids = setup.rows.map(\.id)
        if ids != order {
            for view in list.arrangedSubviews { list.removeArrangedSubview(view); view.removeFromSuperview() }
            rows = [:]
            for (index, row) in setup.rows.enumerated() {
                if index > 0 {
                    let line = WorkbenchTheme.separator()
                    list.addArrangedSubview(line)
                    line.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
                }
                let view = ModelRowView(row, setup: setup)
                let padded = NSView()
                padded.translatesAutoresizingMaskIntoConstraints = false
                padded.addSubview(view)
                view.pin(to: padded, insets: NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0))
                list.addArrangedSubview(padded)
                padded.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
                rows[row.id] = view
            }
            order = ids
        } else {
            for row in setup.rows { rows[row.id]?.update(row) }
        }
    }

    @objc private func finish(_ sender: Any?) { onDone?() }

    @objc private func importFile(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.message = "Choose a model file (GGUF)."
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task {
                let problem = await self.setup.importModel(at: url)
                self.message.stringValue = problem ?? ""
                self.message.isHidden = problem == nil
            }
        }
    }
}
