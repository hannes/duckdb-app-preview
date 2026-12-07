// What was sent while the app is working, over the input: one line for each message or
// drop that waits, each with an x that takes it out again. It stands ABOVE the progress line
// (AskViewController.progressRow: the mark and "Thinking…" of WorkingLineView, Cancel), which stays directly over
// the input; the two are separate rows of the same stack (`bottom`) and never overlap.
// While a turn runs the list says that it is next; after a Stop, or after a relaunch, it
// says that it was not sent and offers "Send" (Return on an empty input does the same).
// The logic is Workbench's (Ask/AskQueue.swift).
import AppKit
import Assistant
import Workbench

@MainActor
final class AskQueueView: NSView {
    var onRemove: (UUID) -> Void = { _ in }
    var onSend: () -> Void = {}

    private let stack = AskTheme.stack(spacing: 3)
    private let title = WorkbenchTheme.label(size: 11.5, color: .secondaryLabelColor)
    private lazy var sendButton: NSButton = {
        let button = AskTheme.smallButton("Send", target: self, action: #selector(send(_:)))
        button.toolTip = "Ask these now, together (Return in the empty field)"
        return button
    }()
    private lazy var header = AskTheme.stack([title, sendButton], vertical: false, spacing: 8, alignment: .centerY)
    private var items: [AskQueued] = []
    private var shown = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.pin(to: self)
        setAccessibilityLabel("Messages that wait")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `held`: nothing sends it but the person (after a Stop, after a relaunch). `canSend`: no turn is running.
    func show(_ items: [AskQueued], held: Bool, canSend: Bool) {
        isHidden = items.isEmpty
        let key = items.map { "\($0.id)" }.joined() + "\(held)\(canSend)"
        guard key != shown else { return }
        shown = key
        self.items = items
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        guard !items.isEmpty else { return }
        title.stringValue = held ? "Not sent" : "Next, when \(AppName.display) is ready"
        sendButton.isHidden = !(held && canSend)
        stack.addArrangedSubview(header)
        for (index, item) in items.enumerated() {
            let text = WorkbenchTheme.label(item.words, size: 12.5)
            text.lineBreakMode = .byTruncatingTail
            text.maximumNumberOfLines = 2
            text.toolTip = item.words
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.setContentHuggingPriority(.init(1), for: .horizontal)
            let remove = NSButton(image: WorkbenchTheme.symbol("xmark", "Remove", size: 8.5, weight: .semibold), target: self, action: #selector(remove(_:)))
            remove.isBordered = false
            remove.contentTintColor = .tertiaryLabelColor
            remove.tag = index
            remove.toolTip = "Do not send this"
            remove.setAccessibilityLabel("Remove “\(item.words)”")
            let row = AskTheme.stack([text, remove], vertical: false, spacing: 6, alignment: .firstBaseline)
            if item.dropped != nil {
                let icon = NSImageView(image: WorkbenchTheme.symbol("doc", "Dropped", size: 10.5))
                icon.contentTintColor = .secondaryLabelColor
                row.insertArrangedSubview(icon, at: 0)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    /// For pictures and checks: how many lines wait, and whether "Send" is offered.
    var rowCountForShots: Int { isHidden ? 0 : items.count }
    var offersSendForShots: Bool { !isHidden && !sendButton.isHidden }

    @objc private func remove(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        onRemove(items[sender.tag].id)
    }

    @objc private func send(_ sender: Any?) { onSend() }
}
