// The upper part of a database window's content: the query tabs with their editor and, at
// its bottom edge, what belongs to the window or to a run rather than to a result: the
// window's notice line, and the slim strip of a run that is in flight while the tab has no
// results area yet (a tab is its editor alone until something has produced a result).
import AppKit
import Workbench

/// A run in flight under a tab that has no results area: how long, how far, and Cancel.
final class RunProgressStripView: NSView {
    static let height: CGFloat = 30
    private let bar = WorkbenchTheme.progress("Progress of the statement")
    private let label = WorkbenchTheme.label("", size: 11, color: .secondaryLabelColor)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var heightConstraint: NSLayoutConstraint!
    var onCancel: (() -> Void)?
    private(set) var isShown = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        bar.isIndeterminate = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cancelButton.controlSize = .small
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed(_:))
        cancelButton.toolTip = "Cancel the running statement (⌘.)"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        let line = WorkbenchTheme.separator()
        for sub in [line, bar, label, cancelButton] as [NSView] { addSubview(sub) }
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            heightConstraint,
            line.topAnchor.constraint(equalTo: topAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 150),
            label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            cancelButton.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 10),
            cancelButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            cancelButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        clipsToBounds = true
        isHidden = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("Running statement")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter progress: `nil` hides the strip.
    func show(_ progress: RunProgressState?, text: String = "") {
        guard let progress else {
            guard isShown else { return }
            isShown = false
            bar.stopAnimation(nil)
            heightConstraint.constant = 0
            isHidden = true
            return
        }
        switch progress.bar {
        case .indeterminate:
            if !bar.isIndeterminate { bar.isIndeterminate = true }
            bar.startAnimation(nil)
        case .determinate(let fraction):
            if bar.isIndeterminate { bar.stopAnimation(nil); bar.isIndeterminate = false }
            bar.doubleValue = fraction
        }
        label.stringValue = text.isEmpty ? progress.label : text + " · " + progress.label
        if !isShown {
            isShown = true
            heightConstraint.constant = Self.height
            isHidden = false
        }
    }

    var text: String { label.stringValue }

    @objc private func cancelPressed(_ sender: Any?) { onCancel?() }
}

final class EditorPaneViewController: NSViewController {
    let notice = WindowNoticeBar()
    let progressStrip = RunProgressStripView()
    private let queryArea: NSViewController

    init(queryArea: NSViewController) {
        self.queryArea = queryArea
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        addChild(queryArea)
        queryArea.view.translatesAutoresizingMaskIntoConstraints = false
        for sub in [queryArea.view, notice, progressStrip] { root.addSubview(sub) }
        NSLayoutConstraint.activate([
            queryArea.view.topAnchor.constraint(equalTo: root.topAnchor),
            queryArea.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            queryArea.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            notice.topAnchor.constraint(equalTo: queryArea.view.bottomAnchor),
            notice.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            notice.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            progressStrip.topAnchor.constraint(equalTo: notice.bottomAnchor),
            progressStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            progressStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            progressStrip.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }
}
