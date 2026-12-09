// The Extensions window (Window > Extensions, the toolbar's puzzle piece): DuckDB's core
// extensions with what is built in, installed and loaded in the database window in front, and
// buttons to install, load and update them. Extensions installed from elsewhere are listed
// with their source; new ones are offered from the core repository only.
import AppKit
import DuckDBEngine
import Workbench

@MainActor
final class ExtensionsWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let window: NSWindow
    let model = ExtensionsModel()
    /// The database window whose instance the list is about.
    private(set) weak var owner: DatabaseWindowController?
    private let tableView = NSTableView()
    private let searchField = NSSearchField()
    private let updateAllButton = NSButton(title: "Update All", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let spinner = WorkbenchTheme.progress("Listing the extensions")
    private let statusLabel = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let notice = WorkbenchTheme.label("", size: 13, color: .secondaryLabelColor)
    private let scrollView = NSScrollView()
    private var rows: [ExtensionRow] = []

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 520), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Extensions"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 600, height: 300)
        window.delegate = self
        window.tabbingMode = .disallowed
        build()
        window.center()
        window.setFrameAutosaveName("ExtensionsWindow")
        model.onChange = { [weak self] in self?.refresh() }
    }

    private func build() {
        let root = NSView()
        searchField.placeholderString = "Search extensions"
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setAccessibilityLabel("Search extensions")
        updateAllButton.bezelStyle = .rounded
        updateAllButton.target = self
        updateAllButton.action = #selector(updateAll(_:))
        updateAllButton.translatesAutoresizingMaskIntoConstraints = false
        updateAllButton.toolTip = "Look for newer versions of every installed extension"
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        func column(_ id: String, _ title: String, width: CGFloat, min: CGFloat, resizes: Bool = false) -> NSTableColumn {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = min
            column.resizingMask = resizes ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            tableView.addTableColumn(column)
            return column
        }
        _ = column("name", "Extension", width: 290, min: 160, resizes: true)
        _ = column("version", "Version", width: 76, min: 60)
        _ = column("source", "Source", width: 84, min: 60)
        _ = column("state", "State", width: 130, min: 100)
        _ = column("action", "Action", width: 96, min: 96)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 34
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .none
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.allowsColumnReordering = false
        tableView.setAccessibilityLabel("Extensions")
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.borderType = .noBorder

        notice.alignment = .center
        notice.maximumNumberOfLines = 0
        notice.lineBreakMode = .byWordWrapping
        let line = WorkbenchTheme.separator(), bottomLine = WorkbenchTheme.separator()
        for sub in [searchField, updateAllButton, cancelButton, spinner, line, scrollView, notice, bottomLine, statusLabel] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            searchField.widthAnchor.constraint(equalToConstant: 240),
            updateAllButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            updateAllButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: updateAllButton.leadingAnchor, constant: -8),
            cancelButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: cancelButton.leadingAnchor, constant: -8),
            spinner.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            line.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: line.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomLine.topAnchor.constraint(equalTo: scrollView.bottomAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusLabel.topAnchor.constraint(equalTo: bottomLine.bottomAnchor, constant: 6),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            statusLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            notice.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            notice.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -80),
        ])
        window.contentView = root
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
    }

    /// The database window whose extensions are shown. Extensions belong to an instance: what
    /// is loaded differs per window, what is installed is shared (and shared with the CLI).
    func attach(_ controller: DatabaseWindowController?) {
        let extensions = controller?.model.instance?.extensions
        // (The same window with another instance, after the Terminal or Save Database As, is listed anew: the
        // extensions of the instance that was closed answer nothing any more.)
        if controller === owner, model.shows(extensions), model.phase != .idle {
            model.reload()
            return
        }
        owner = controller
        window.title = controller.map { "Extensions — \($0.model.databaseName)" } ?? "Extensions"
        model.attach(extensions)
        refresh()
    }

    /// From "Install Extension …" under an error: the extension is installed and loaded.
    func install(_ name: String) {
        searchField.stringValue = ""
        model.filter = ""
        model.install(name)
        afterAction()
        if let row = model.visibleRows.firstIndex(where: { $0.info.name == name || $0.info.aliases.contains(name) }) { tableView.scrollRowToVisible(row) }
    }

    private func refresh() {
        rows = model.visibleRows
        tableView.reloadData()
        tableView.sizeToFit()
        var message: String?
        switch model.phase {
        case .idle: message = owner == nil ? "Open a database window to see its extensions." : "The database is not open in the editor."
        case .loading: message = "Loading…"
        case .unavailable(let text): message = text + "\nINSTALL and LOAD work as statements in a query tab."
        case .failed(let text): message = "The extensions could not be listed.\n\(text)"
        case .ready: message = rows.isEmpty ? "No extension matches “\(model.filter)”." : nil
        }
        notice.stringValue = message ?? ""
        notice.isHidden = message == nil
        let ready = model.phase == .ready
        searchField.isEnabled = ready
        updateAllButton.isEnabled = ready && !model.isBusy && model.rows.contains(where: \.canUpdate)
        cancelButton.isHidden = !model.isBusy
        if model.isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let installed = model.rows.filter { $0.info.state == .installed || $0.info.state == .loaded }.count
        let counts = ready ? "\(model.rows.count) extensions, \(installed) installed, \(model.rows.filter { $0.info.state == .builtIn }.count) built in" : ""
        statusLabel.stringValue = [model.summary, counts.isEmpty ? nil : counts + ". Installed extensions are shared with the duckdb command line client."].compactMap { $0 }.joined(separator: " — ")
    }

    @objc private func searchChanged(_ sender: Any?) {
        model.filter = searchField.stringValue
    }

    @objc private func updateAll(_ sender: Any?) {
        model.updateAll()
        afterAction()
    }

    @objc private func cancel(_ sender: Any?) {
        model.cancel()
    }

    /// What was done here on purpose is not announced as an automatic install.
    private func afterAction() {
        let watcher = owner?.extensionWatcher
        Task { [model] in
            await model.wait()
            watcher?.rebase()
        }
    }

    @objc private func rowAction(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        let row = rows[sender.tag]
        if row.canInstall { model.install(row.info.name) } else if row.canLoad { model.load(row.info.name) } else if row.canUpdate { model.update(row.info.name) }
        afterAction()
    }

    func windowWillClose(_ notification: Notification) {
        model.cancel()
    }

    // MARK: the table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if id == "action" {
            let identifier = NSUserInterfaceItemIdentifier("extension-action")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? ExtensionActionCell) ?? {
                let cell = ExtensionActionCell()
                cell.identifier = identifier
                return cell
            }()
            let title: String? = item.canInstall ? "Install" : item.canLoad ? "Load" : item.canUpdate ? "Update" : nil
            cell.show(title: title, busy: item.activity != .none, enabled: !model.isBusy, tag: row, target: self, action: #selector(rowAction(_:)), name: item.info.name)
            return cell
        }
        let identifier = NSUserInterfaceItemIdentifier("extension-" + id)
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? TwoLineCell) ?? {
            let cell = TwoLineCell()
            cell.identifier = identifier
            return cell
        }()
        switch id {
        case "name":
            let aliases = item.info.aliases.isEmpty ? "" : "  (\(item.info.aliases.joined(separator: ", ")))"
            cell.show(item.info.name + aliases, item.info.description, primaryWeight: .semibold)
        case "version":
            cell.show(item.info.version ?? "–", nil, monospaced: true, dimmed: item.info.version == nil)
        case "source":
            cell.show(item.sourceText, nil, dimmed: item.info.state == .builtIn || item.info.state == .available)
        default:
            // Each state has its own sign: part of DuckDB, loaded, installed but not loaded, not installed; a spinner while something is done to it.
            let sign: (String, NSColor)
            switch item.info.state {
            case .builtIn: sign = ("checkmark.seal.fill", .secondaryLabelColor)
            case .loaded: sign = ("checkmark.circle.fill", .systemGreen)
            case .installed: sign = ("arrow.down.circle", .systemBlue)
            case .available: sign = ("circle.dashed", .tertiaryLabelColor)
            }
            cell.show(item.stateText, item.error ?? item.note, sign: sign, busy: item.activity != .none, secondaryColor: item.error == nil ? .secondaryLabelColor : .systemRed)
        }
        return cell
    }
}

/// A cell with one or two lines of text and, for the state, its sign (or a spinner).
private final class TwoLineCell: NSTableCellView {
    private let primary = WorkbenchTheme.label("", size: 12)
    private let secondary = WorkbenchTheme.label("", size: 10.5, color: .secondaryLabelColor)
    private let sign = NSImageView()
    private let spinner = WorkbenchTheme.progress("Working on the extension")
    private var primaryLeading: NSLayoutConstraint!
    private var centered: NSLayoutConstraint!
    private var top: NSLayoutConstraint!

    init() {
        super.init(frame: .zero)
        sign.translatesAutoresizingMaskIntoConstraints = false
        sign.imageScaling = .scaleProportionallyDown
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        for sub in [sign, spinner, primary, secondary] as [NSView] { addSubview(sub) }
        textField = primary
        primaryLeading = primary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        centered = primary.centerYAnchor.constraint(equalTo: centerYAnchor)
        top = primary.topAnchor.constraint(equalTo: topAnchor, constant: 3)
        NSLayoutConstraint.activate([
            sign.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            sign.centerYAnchor.constraint(equalTo: primary.centerYAnchor),
            sign.widthAnchor.constraint(equalToConstant: 14),
            sign.heightAnchor.constraint(equalToConstant: 14),
            spinner.centerXAnchor.constraint(equalTo: sign.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: sign.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),
            primaryLeading,
            primary.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            secondary.topAnchor.constraint(equalTo: primary.bottomAnchor, constant: 0),
            secondary.leadingAnchor.constraint(equalTo: primary.leadingAnchor),
            secondary.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ first: String, _ second: String?, primaryWeight: NSFont.Weight = .regular, monospaced: Bool = false, dimmed: Bool = false,
              sign symbol: (name: String, color: NSColor)? = nil, busy: Bool = false, secondaryColor: NSColor = .secondaryLabelColor) {
        primary.stringValue = first
        primary.font = monospaced ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12, weight: primaryWeight)
        primary.textColor = dimmed ? .tertiaryLabelColor : .labelColor
        secondary.stringValue = second ?? ""
        secondary.isHidden = second == nil
        secondary.textColor = secondaryColor
        secondary.toolTip = second
        sign.isHidden = symbol == nil || busy
        if let symbol {
            sign.image = WorkbenchTheme.symbol(symbol.name, first, size: 12, weight: .medium)
            sign.contentTintColor = symbol.color
        }
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        primaryLeading.constant = symbol == nil ? 2 : 21
        top.isActive = second != nil
        centered.isActive = second == nil
        toolTip = second == nil ? nil : "\(first)\n\(second ?? "")"
    }
}

private final class ExtensionActionCell: NSView {
    private let button = NSButton(title: "", target: nil, action: nil)
    private let spinner = WorkbenchTheme.progress("Working on the extension")

    init() {
        super.init(frame: .zero)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        addSubview(spinner)
        NSLayoutConstraint.activate([
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            button.widthAnchor.constraint(equalToConstant: 78),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(title: String?, busy: Bool, enabled: Bool, tag: Int, target: AnyObject, action: Selector, name: String) {
        button.isHidden = title == nil || busy
        button.title = title ?? ""
        button.isEnabled = enabled
        button.tag = tag
        button.target = target
        button.action = action
        button.setAccessibilityLabel("\(title ?? "") \(name)")
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
}
