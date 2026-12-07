// The rows the UI mode adds to the panes of the Settings window: standard controls over
// Workbench.WorkbenchSettings (and the two of asking). Every control applies at once.
import AppKit
import LauncherCore
import DuckDBEngine
import Workbench

@MainActor
final class WorkbenchSettingsRows: NSObject {
    private let settings: WorkbenchSettings
    private let mode = NSPopUpButton()
    private let livePreview = NSButton(checkboxWithTitle: "Preview queries while typing", target: nil, action: nil)
    private let rowLimit = NSPopUpButton()
    private let timeBudget = NSPopUpButton()
    private let explorer = NSButton(checkboxWithTitle: "Show the Column Explorer beside results", target: nil, action: nil)
    private let autoinstall = NSButton(checkboxWithTitle: "Install core extensions automatically when a query needs them", target: nil, action: nil)
    private let resultCache = NSPopUpButton()
    private let remotePreviews = NSPopUpButton()
    private let markers = NSButton(checkboxWithTitle: "Show preview markers in the editor", target: nil, action: nil)
    private let keepResults = NSButton(checkboxWithTitle: "Keep results between launches", target: nil, action: nil)
    private let reattach = NSButton(checkboxWithTitle: "Reattach databases from the last session", target: nil, action: nil)
    private let atLaunch = NSPopUpButton()
    private let scratchOnDisk = NSButton(checkboxWithTitle: "Keep scratch databases on disk between launches", target: nil, action: nil)
    private let autoFormat = NSPopUpButton()
    private let keywordCase = NSPopUpButton()
    private let formatOnPaste = NSButton(checkboxWithTitle: "Format pasted statements", target: nil, action: nil)
    private let hoverDocumentation = NSButton(checkboxWithTitle: "Show documentation when the pointer rests on a name", target: nil, action: nil)
    private let signatureHelp = NSButton(checkboxWithTitle: "Show a function’s signature while typing its arguments", target: nil, action: nil)
    private let autoClosePairs = NSButton(checkboxWithTitle: "Close brackets and quotes automatically", target: nil, action: nil)
    private let hideQueryLog = NSButton(checkboxWithTitle: "Hide the query log in Ask", target: nil, action: nil)
    private let clearUnpacked = NSButton(title: "Clear Unpacked Files", target: nil, action: nil)
    private let unpackedSize = NSTextField(labelWithString: "")
    private let askSettings: AskSettings
    private var observer: NSObjectProtocol?
    private var askObserver: NSObjectProtocol?

    private static let rowLimits = [100, 1_000, 10_000, 100_000]
    private static let timeBudgets: [TimeInterval] = [0.1, 0.2, 0.4, 1, 2, 5]
    static func title(_ mode: AutoFormatMode) -> String {
        switch mode {
        case .asYouType: return "While typing"
        case .onStatementEnd: return "When a statement ends (;)"
        case .onRun: return "When a statement is run"
        case .never: return "Only with Format SQL (⌥⌘L)"
        }
    }
    static func title(_ keywordCase: SQLFormatOptions.KeywordCase) -> String {
        switch keywordCase {
        case .upper: return "UPPER CASE"
        case .lower: return "lower case"
        case .keep: return "As typed"
        }
    }

    init(settings: WorkbenchSettings = WorkbenchSettings(), askSettings: AskSettings = AskSettings()) {
        self.settings = settings
        self.askSettings = askSettings
        super.init()
        observer = NotificationCenter.default.addObserver(forName: WorkbenchSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        askObserver = NotificationCenter.default.addObserver(forName: AskSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let askObserver { NotificationCenter.default.removeObserver(askObserver) }
    }

    /// The rows of the database windows' settings that belong in `pane` of the Settings
    /// window (Workbench.SettingsPane says which setting is where). Every control carries the
    /// key it changes (`SettingsRow.mark`).
    func rows(for pane: SettingsPane) -> [SettingsRow] {
        prepare()
        switch pane {
        case .general:
            return [SettingsRow("When \(AppIdentity.name) opens:", atLaunch), SettingsRow("New windows:", mode)]
        case .ask:
            return [SettingsRow("Query log:", hideQueryLog), SettingsRow("Unpacked files:", unpackedRow)]
        case .editor:
            return [SettingsRow("Live preview:", livePreview), SettingsRow(limits), SettingsRow(remote), SettingsRow(markers),
                    SettingsRow("Format SQL:", autoFormat), SettingsRow(keywords), SettingsRow(formatOnPaste),
                    SettingsRow("Editor:", hoverDocumentation), SettingsRow(signatureHelp), SettingsRow(autoClosePairs)]
        case .data:
            return [SettingsRow("Databases:", reattach), SettingsRow(scratchOnDisk),
                    SettingsRow("Results:", explorer), SettingsRow(kept), SettingsRow(keepResults), SettingsRow(SettingsRow.note("Kept results are stored on this Mac, under the Caches folder.")),
                    SettingsRow("Extensions:", autoinstall), SettingsRow(SettingsRow.note("Off, a query that needs an extension asks first. Applies to databases opened from now on."))]
        }
    }

    private var isPrepared = false
    private lazy var remote = Self.line([NSTextField(labelWithString: "Preview remote files while typing:"), remotePreviews])
    private lazy var kept = Self.line([NSTextField(labelWithString: "Keep previous results up to"), resultCache])
    private lazy var keywords = Self.line([NSTextField(labelWithString: "Keywords:"), keywordCase])
    private lazy var limits = Self.line([NSTextField(labelWithString: "Up to"), rowLimit, NSTextField(labelWithString: "within"), timeBudget])
    private lazy var unpackedRow = Self.line([clearUnpacked, unpackedSize], spacing: 8)

    private static func line(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = spacing
        return stack
    }

    /// Fills the controls in and says what each one changes. Once.
    private func prepare() {
        guard !isPrepared else { return }
        isPrepared = true
        for choice in WindowMode.allCases { mode.addItem(withTitle: choice.title) }
        for limit in Self.rowLimits { rowLimit.addItem(withTitle: "\(Words.count(limit)) rows") }
        for budget in Self.timeBudgets { timeBudget.addItem(withTitle: budget < 1 ? "\(Int(budget * 1000)) ms" : "\(Int(budget)) s") }
        for mode in RemotePreviewMode.allCases { remotePreviews.addItem(withTitle: mode == .on ? "On" : mode == .ask ? "Ask first" : "Off") }
        remotePreviews.setAccessibilityLabel("Preview remote files while typing")
        for megabytes in WorkbenchSettings.resultCacheChoices {
            resultCache.addItem(withTitle: megabytes == 0 ? "Unlimited" : megabytes >= 1024 ? "\(megabytes / 1024) GB" : "\(megabytes) MB")
        }
        resultCache.setAccessibilityLabel("Keep previous results up to")
        atLaunch.addItems(withTitles: ["Restore windows and tabs from last time", "Start with a new window"])
        atLaunch.setAccessibilityLabel("When \(AppIdentity.name) opens")
        atLaunch.toolTip = "Holding ⇧ while \(AppIdentity.name) opens starts with a new window once."
        scratchOnDisk.toolTip = "Off, a new unsaved database is in memory: fast, and its tables are gone when the app ends (File > Save Database As… keeps them). On, it is a file of the app’s: its tables come back, and loading much data is slower."
        for choice in AutoFormatMode.allCases { autoFormat.addItem(withTitle: Self.title(choice)) }
        for choice in SQLFormatOptions.KeywordCase.allCases { keywordCase.addItem(withTitle: Self.title(choice)) }
        autoFormat.setAccessibilityLabel("Format SQL")
        keywordCase.setAccessibilityLabel("Keywords when formatting")
        let keyed: [(NSControl, String)] = [
            (atLaunch, WorkbenchSettings.Key.restoreWindows), (scratchOnDisk, WorkbenchSettings.Key.keepScratchOnDisk), (mode, WorkbenchSettings.Key.defaultMode),
            (livePreview, WorkbenchSettings.Key.livePreview), (rowLimit, WorkbenchSettings.Key.previewRowLimit), (timeBudget, WorkbenchSettings.Key.previewTimeBudget),
            (explorer, WorkbenchSettings.Key.showColumnExplorer), (autoinstall, WorkbenchSettings.Key.autoinstallExtensions),
            (resultCache, WorkbenchSettings.Key.resultCacheMegabytes), (keepResults, WorkbenchSettings.Key.keepResultsBetweenLaunches),
            (remotePreviews, WorkbenchSettings.Key.remotePreviews), (markers, WorkbenchSettings.Key.showPreviewMarkers), (reattach, WorkbenchSettings.Key.reattachDatabases),
            (autoFormat, WorkbenchSettings.Key.autoFormat), (keywordCase, WorkbenchSettings.Key.keywordCase), (formatOnPaste, WorkbenchSettings.Key.formatOnPaste),
            (hoverDocumentation, WorkbenchSettings.Key.hoverDocumentation), (signatureHelp, WorkbenchSettings.Key.signatureHelp),
            (autoClosePairs, WorkbenchSettings.Key.autoClosePairs), (hideQueryLog, AskSettings.Key.hidesQueryLog),
        ]
        for (control, key) in keyed {
            control.target = self
            control.action = #selector(changed(_:))
            SettingsRow.mark(control, key)
        }
        mode.setAccessibilityLabel("Open new windows in")
        rowLimit.setAccessibilityLabel("Rows of a live preview")
        timeBudget.setAccessibilityLabel("Time budget of a live preview")
        // Archives that were dropped or asked about are unpacked into the app's caches: what they take, and a way to free it.
        clearUnpacked.target = self
        clearUnpacked.action = #selector(clearUnpackedFiles(_:))
        clearUnpacked.toolTip = "Archives (zip, tar) that \(AppIdentity.name) unpacked to look into them. They are unpacked again when needed; those not used for a week go by themselves."
        unpackedSize.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        unpackedSize.textColor = .secondaryLabelColor
        refreshUnpacked()
        hideQueryLog.toolTip = "Off, every answer shows the statements \(AppIdentity.name) ran, with what came back. On, they are folded to one line that opens with a click."
        refresh()
    }

    /// The window is shown again: what may have changed behind its back is read again.
    func windowWillShow() {
        guard isPrepared else { return }
        refreshUnpacked()
        refresh()
    }

    private func refresh() {
        atLaunch.selectItem(at: settings.restoreWindows ? 0 : 1)
        scratchOnDisk.state = settings.keepScratchOnDisk ? .on : .off
        mode.selectItem(at: WindowMode.allCases.firstIndex(of: settings.defaultMode) ?? 0)
        livePreview.state = settings.livePreview ? .on : .off
        // The nearest of the choices, should the stored value be another one.
        rowLimit.selectItem(at: Self.rowLimits.enumerated().min { abs($0.element - settings.previewRowLimit) < abs($1.element - settings.previewRowLimit) }?.offset ?? 1)
        timeBudget.selectItem(at: Self.timeBudgets.enumerated().min { abs($0.element - settings.previewTimeBudget) < abs($1.element - settings.previewTimeBudget) }?.offset ?? 2)
        rowLimit.isEnabled = settings.livePreview
        timeBudget.isEnabled = settings.livePreview
        explorer.state = settings.showColumnExplorer ? .on : .off
        hideQueryLog.state = askSettings.hidesQueryLog ? .on : .off
        autoinstall.state = settings.autoinstallExtensions ? .on : .off
        keepResults.state = settings.keepResultsBetweenLaunches ? .on : .off
        remotePreviews.selectItem(at: RemotePreviewMode.allCases.firstIndex(of: settings.remotePreviews) ?? 0)
        remotePreviews.isEnabled = settings.livePreview
        markers.state = settings.showPreviewMarkers ? .on : .off
        reattach.state = settings.reattachDatabases ? .on : .off
        resultCache.selectItem(at: WorkbenchSettings.resultCacheChoices.firstIndex(of: settings.resultCacheMegabytes) ?? 1)
        autoFormat.selectItem(at: AutoFormatMode.allCases.firstIndex(of: settings.autoFormat) ?? 0)
        keywordCase.selectItem(at: SQLFormatOptions.KeywordCase.allCases.firstIndex(of: settings.keywordCase) ?? 0)
        formatOnPaste.state = settings.formatOnPaste ? .on : .off
        hoverDocumentation.state = settings.showHoverDocumentation ? .on : .off
        signatureHelp.state = settings.showSignatureHelp ? .on : .off
        autoClosePairs.state = settings.autoClosePairs ? .on : .off
    }

    /// What the unpacked archives take, counted off the main thread.
    private func refreshUnpacked() {
        Task { [weak self] in
            let bytes = await Task.detached { AskArchive.size() }.value
            self?.unpackedSize.stringValue = bytes == 0 ? "No unpacked archives" : "Unpacked archives take \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
            self?.clearUnpacked.isEnabled = bytes > 0
        }
    }

    @objc private func clearUnpackedFiles(_ sender: Any?) {
        Task { [weak self] in
            await Task.detached { AskArchive.clear() }.value
            self?.refreshUnpacked()
        }
    }

    @objc private func changed(_ sender: NSControl) {
        switch sender {
        case atLaunch: settings.restoreWindows = atLaunch.indexOfSelectedItem == 0
        case scratchOnDisk: settings.keepScratchOnDisk = scratchOnDisk.state == .on
        case mode: settings.defaultMode = WindowMode.allCases[max(0, mode.indexOfSelectedItem)]
        case livePreview: settings.livePreview = livePreview.state == .on
        case rowLimit: settings.previewRowLimit = Self.rowLimits[max(0, rowLimit.indexOfSelectedItem)]
        case timeBudget: settings.previewTimeBudget = Self.timeBudgets[max(0, timeBudget.indexOfSelectedItem)]
        case explorer: settings.showColumnExplorer = explorer.state == .on
        case hideQueryLog: askSettings.hidesQueryLog = hideQueryLog.state == .on
        case autoinstall: settings.autoinstallExtensions = autoinstall.state == .on
        case remotePreviews: settings.remotePreviews = RemotePreviewMode.allCases[max(0, remotePreviews.indexOfSelectedItem)]
        case markers: settings.showPreviewMarkers = markers.state == .on
        case reattach: settings.reattachDatabases = reattach.state == .on
        case keepResults: settings.keepResultsBetweenLaunches = keepResults.state == .on
        case resultCache: settings.resultCacheMegabytes = WorkbenchSettings.resultCacheChoices[max(0, resultCache.indexOfSelectedItem)]
        case autoFormat: settings.autoFormat = AutoFormatMode.allCases[max(0, autoFormat.indexOfSelectedItem)]
        case keywordCase: settings.keywordCase = SQLFormatOptions.KeywordCase.allCases[max(0, keywordCase.indexOfSelectedItem)]
        case formatOnPaste: settings.formatOnPaste = formatOnPaste.state == .on
        case hoverDocumentation: settings.showHoverDocumentation = hoverDocumentation.state == .on
        case signatureHelp: settings.showSignatureHelp = signatureHelp.state == .on
        case autoClosePairs: settings.autoClosePairs = autoClosePairs.state == .on
        default: break
        }
    }
}
