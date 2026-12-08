// The start page of a conversation (a model is ready, nothing has been asked yet; a new,
// empty conversation tab shows it too). From the top: the heading and what the app does;
// a rounded, dashed area that says where files go, with the page's one button in it, Open…
// (the app's one Open panel: files, folders, databases); the suggestions, which are the very
// control of the questions under an answer (AskTheme.suggestionButton), the first of them
// the sample that comes with the app when it does; and what was opened recently, as cards
// (the list of File > Open Recent). What is empty is not there: no sample in the bundle, no
// line for it; nothing opened yet, no cards and no heading for them.
import AppKit
import Workbench

@MainActor
final class AskStartPageView: NSStackView {
    var onSuggest: (String) -> Void = { _ in }
    var onOpen: () -> Void = {}
    var onOpenRecent: (String) -> Void = { _ in }
    var onSample: (AskSample) -> Void = { _ in }
    private let dropArea: StartDropAreaView
    private var subtitle: NSView?
    /// The rows of cards after the first.
    private var furtherCards: [NSView] = []
    private let sample: AskSample?
    private let questions: [String]

    /// While something that can be dropped is over the window (the whole window takes it; the area shows it).
    var isDropTarget = false { didSet { dropArea.isTarget = isDropTarget } }

    /// For pictures and checks: what the page offers.
    var suggestionTitlesForShots: [String] { (sample.map { [$0.title] } ?? []) + questions }
    private(set) var recentCountForShots = 0

    init(hasData: Bool, recents: [RecentItem], sample: AskSample?, suggestions: [String], appName: String) {
        let open = NSButton(title: "Open…", target: nil, action: nil)
        dropArea = StartDropAreaView(open: open)
        self.sample = hasData ? nil : sample
        questions = suggestions
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 12
        translatesAutoresizingMaskIntoConstraints = false

        let heading = WorkbenchTheme.label("Tell me about my data", size: 22, weight: .semibold)
        addArrangedSubview(heading)
        // Beside the heading, outside the stack's own arrangement: the page is as tall and as wide as without it.
        let help = HelpButton(.askStart)
        addSubview(help)
        NSLayoutConstraint.activate([help.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 8), help.centerYAnchor.constraint(equalTo: heading.centerYAnchor, constant: 1)])
        let words = "Ask questions about your data, in plain language. Your data and questions never leave this computer. Or just ask how something works in DuckDB."
        let subtitle = AskTheme.label(AskTheme.attributed([.text(words)], color: .secondaryLabelColor), selectable: false)
        subtitle.alignment = .center
        addArrangedSubview(subtitle)
        self.subtitle = subtitle
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 560).isActive = true
        setCustomSpacing(18, after: subtitle)

        // The page's one button, and its main action: larger than anything else on it.
        open.target = self
        open.action = #selector(open(_:))
        open.bezelStyle = .rounded
        open.controlSize = .large
        open.image = WorkbenchTheme.symbol("folder", "Open", size: 14)
        open.imagePosition = .imageLeading
        open.bezelColor = .controlAccentColor
        open.toolTip = "Open files, folders or DuckDB databases (⌘O)"
        addArrangedSubview(dropArea)
        setCustomSpacing(16, after: dropArea)

        // The suggestions: as under an answer, one under the other, each a line that asks when it is clicked.
        var lines: [NSButton] = []
        if let sample = self.sample {
            let line = AskTheme.suggestionButton(sample.title, target: self, action: #selector(trySample(_:)))
            line.toolTip = sample.about
            line.setAccessibilityLabel(sample.title)
            lines.append(line)
        }
        for (index, question) in questions.enumerated() {
            let line = AskTheme.suggestionButton(question, target: self, action: #selector(suggest(_:)))
            line.tag = index
            lines.append(line)
        }
        if !lines.isEmpty {
            let block = AskTheme.stack(lines, spacing: AskTheme.suggestionSpacing)
            addArrangedSubview(block)
        }

        if !recents.isEmpty {
            setCustomSpacing(20, after: arrangedSubviews.last ?? dropArea)
            let heading = WorkbenchTheme.label("Recent", size: 11, weight: .semibold, color: .secondaryLabelColor)
            addArrangedSubview(heading)
            setCustomSpacing(7, after: heading)
            // Cards, two beside each other; four at most (the menu has them all).
            let shown = Array(recents.prefix(4))
            recentCountForShots = shown.count
            for start in stride(from: 0, to: shown.count, by: 2) {
                let cards = shown[start..<min(start + 2, shown.count)].map { item -> NSView in
                    let card = StartRecentCard(item: item)
                    card.onClick = { [weak self] in self?.onOpenRecent(item.path) }
                    return card
                }
                let line = AskTheme.stack(cards, vertical: false, spacing: 10, alignment: .centerY)
                addArrangedSubview(line)
                setCustomSpacing(8, after: line)
                if start > 0 { furtherCards.append(line) }
            }
        }
    }

    /// The page is made to fit a height, as far as it can be: in a short window the second
    /// row of cards goes first (the menu has them all), then the words under the heading and
    /// the line of kinds. What is left is the heading, where files go with Open…, the
    /// suggestions and one row of cards; a window too short even for that scrolls.
    func fit(height: CGFloat) {
        let steps: [(NSView?) -> Void] = [{ _ in }, { [self] _ in furtherCards.forEach { $0.isHidden = true } }, { [self] _ in subtitle?.isHidden = true; dropArea.showsKinds = false }]
        furtherCards.forEach { $0.isHidden = false }
        subtitle?.isHidden = false
        dropArea.showsKinds = true
        for step in steps {
            step(nil)
            layoutSubtreeIfNeeded()
            if fittingSize.height <= height { return }
        }
    }
    /// For pictures and checks: how many cards can be seen.
    var visibleRecentCountForShots: Int { furtherCards.contains { $0.isHidden } ? min(2, recentCountForShots) : recentCountForShots }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func open(_ sender: Any?) { onOpen() }
    @objc private func suggest(_ sender: NSButton) { if questions.indices.contains(sender.tag) { onSuggest(questions[sender.tag]) } }
    @objc private func trySample(_ sender: Any?) { if let sample { onSample(sample) } }
}

/// A rounded, dashed area that says where files go. It takes no drop itself (the whole
/// conversation does); it shows that one is coming.
@MainActor
final class StartDropAreaView: NSView {
    var isTarget = false { didSet { if isTarget != oldValue { needsDisplay = true; symbol.contentTintColor = isTarget ? .controlAccentColor : .tertiaryLabelColor } } }
    var showsKinds = true {
        didSet {
            kinds.isHidden = !showsKinds
            (words.superview as? NSStackView)?.setCustomSpacing(showsKinds ? 5 : 14, after: words)
        }
    }
    private let words = WorkbenchTheme.label("Drop files or folders here", size: 14, color: .secondaryLabelColor)
    private let kinds = WorkbenchTheme.label("CSV, Parquet, JSON, Excel, archives, DuckDB databases", size: 11.5, color: .tertiaryLabelColor)
    private let symbol = NSImageView(image: WorkbenchTheme.symbol("square.and.arrow.down", "Drop", size: 26, weight: .light))

    init(open: NSButton) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        symbol.contentTintColor = .tertiaryLabelColor
        let stack = AskTheme.stack([symbol, words, kinds, open], spacing: 5, alignment: .centerX)
        stack.setCustomSpacing(8, after: symbol)
        stack.setCustomSpacing(14, after: kinds)

        addSubview(stack)
        let width = widthAnchor.constraint(equalToConstant: 520)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 12, yRadius: 12)
        if isTarget {
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 2
        } else {
            NSColor.tertiaryLabelColor.setStroke()
            path.lineWidth = 1.5
            path.setLineDash([6, 5], count: 2, phase: 0)
        }
        path.stroke()
    }
}

/// Something that was opened before: its icon, its name, what and where it is. A click opens it again.
@MainActor
final class StartRecentCard: NSView {
    var onClick: () -> Void = {}
    private var hovered = false { didSet { paint() } }

    init(item: RecentItem) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSWorkspace.shared.icon(forFile: item.path)
        icon.size = NSSize(width: 32, height: 32)
        let image = NSImageView(image: icon)
        let name = WorkbenchTheme.label(item.name, size: 13, weight: .medium)
        let detail = WorkbenchTheme.label(item.detail, size: 11, color: .secondaryLabelColor)
        for label in [name, detail] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = AskTheme.stack([name, detail], spacing: 1)
        let row = AskTheme.stack([image, text], vertical: false, spacing: 9, alignment: .centerY)
        addSubview(row)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 255),
            image.widthAnchor.constraint(equalToConstant: 32),
            image.heightAnchor.constraint(equalToConstant: 32),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
        toolTip = item.path
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Open \(item.name), \(item.detail)")
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked(_:))))
        paint()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.backgroundColor = (hovered ? NSColor.labelColor.withAlphaComponent(0.06) : NSColor.textBackgroundColor.withAlphaComponent(0.5)).cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    @objc private func clicked(_ sender: Any?) { onClick() }
}

// MARK: - pictures

extension AskStartPageView {
    /// `--render-shots <dir> --ask --only start`: the start page in a large and a small window,
    /// idle and while something is dragged over it, without recents and with four, in a
    /// window with several conversations, and beside it a conversation with its suggestions
    /// (the same control). Holds as well that nothing of the page is cut off in the small window.
    static func pictures(of controller: DatabaseWindowController, suffix: String, options: Shots.Options) async throws {
        guard let first = controller.surfaces.ask else { throw Shots.Failure(description: "no conversation for the start page") }
        // Things that were opened before, of every kind: they are there, so that each has its icon.
        let data = options.home.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: data.appendingPathComponent("harbour-data", isDirectory: true), withIntermediateDirectories: true)
        for name in ["orders-2026.parquet", "webshop.duckdb", "readings.csv"] where !FileManager.default.fileExists(atPath: data.appendingPathComponent(name).path) {
            try Data().write(to: data.appendingPathComponent(name))
        }
        let recents = [RecentItem(path: data.appendingPathComponent("orders-2026.parquet").path, name: "orders-2026.parquet", kind: .data, detail: "Parquet · ~/Data"),
                       RecentItem(path: data.appendingPathComponent("harbour-data").path, name: "harbour-data", kind: .folder, detail: "Folder · ~/Data"),
                       RecentItem(path: data.appendingPathComponent("webshop.duckdb").path, name: "webshop.duckdb", kind: .database, detail: "Database · ~/Data"),
                       RecentItem(path: data.appendingPathComponent("readings.csv").path, name: "readings.csv", kind: .data, detail: "CSV · ~/Data/2026/station-7")]
        let penguins = AskSample(name: "the Palmer penguins", about: "", files: [], questions: AskSample.penguinQuestions)
        let large = NSSize(width: 1860, height: 1100), small = NSSize(width: 820, height: 600)
        func show(_ ask: AskViewController, _ items: [RecentItem], _ size: NSSize) async {
            Shots.place(controller.window, size: size)
            ask.sample = penguins
            ask.showRecentsForShots(items)
            await Shots.pause(0.25)
        }
        func holdsAll(_ ask: AskViewController, _ what: String) throws {
            guard let page = ask.startPage else { throw Shots.Failure(description: "\(what): no start page") }
            guard page.suggestionTitlesForShots == ["Try it with the Palmer penguins", "How do I read a CSV file that uses semicolons?", "What changed in DuckDB 2.0?"] else {
                throw Shots.Failure(description: "\(what): the page offers \(page.suggestionTitlesForShots)")
            }
            guard ask.startPageOverflowForShots <= 0.5 else { throw Shots.Failure(description: "\(what): \(ask.startPageOverflowForShots) points of the start page are out of sight") }
        }
        for (size, sizeName) in [(large, "large"), (small, "small")] {
            await show(first, recents, size)
            guard first.startPage?.recentCountForShots == 4 else { throw Shots.Failure(description: "the page does not show four recent items") }
            try holdsAll(first, "four recents, \(sizeName)")
            try Shots.capture(controller.window, "start-\(sizeName)\(suffix)", in: options)
            // Something is being dragged over the window.
            first.showDropTargetForShots(true)
            await Shots.pause(0.15)
            try Shots.capture(controller.window, "start-\(sizeName)-dragging\(suffix)", in: options)
            first.showDropTargetForShots(false)
            await show(first, [], size)
            guard first.startPage?.recentCountForShots == 0 else { throw Shots.Failure(description: "the page shows recent items when there are none") }
            try holdsAll(first, "no recents, \(sizeName)")
            try Shots.capture(controller.window, "start-no-recents-\(sizeName)\(suffix)", in: options)
        }
        // The list of what was opened changes while the page shows (a file opened in another window, Clear Menu): the page follows.
        first.recentPaths = { [recents[0].path, recents[3].path] }
        NotificationCenter.default.post(name: WorkbenchSettings.didChange, object: nil)
        for _ in 0..<40 where first.startPage?.recentCountForShots != 2 { await Shots.pause(0.05) }
        guard first.startPage?.recentCountForShots == 2 else {
            throw Shots.Failure(description: "the page shows \(first.startPage?.recentCountForShots ?? -1) recent items after the list changed to two")
        }
        // Without the sample in the bundle there is no line for it.
        first.sample = nil
        first.showRecentsForShots([])
        guard first.startPage?.suggestionTitlesForShots.count == 2 else { throw Shots.Failure(description: "a line for a sample that is not there") }
        // A second conversation: the strip of tabs is there, and the new, empty tab is the start page.
        await show(first, recents, large)
        controller.surfaces.askArea?.newConversation()
        await Shots.pause(0.3)
        guard let second = controller.surfaces.ask, second !== first, controller.surfaces.askArea?.showsStrip == true else { throw Shots.Failure(description: "no second conversation with a strip of tabs") }
        for (size, sizeName) in [(large, "large"), (small, "small")] {
            await show(second, recents, size)
            try holdsAll(second, "with the tab strip, \(sizeName)")
            try Shots.capture(controller.window, "start-tab-strip-\(sizeName)\(suffix)", in: options)
        }
        // The same window with an answer in the tab: its suggestions are the control of the start page's.
        var turn = AskTurn(question: "penguins.parquet")
        turn.answer = "344 penguins of three species (Adelie, Chinstrap, Gentoo) on three islands, measured 2007 to 2009: bill length and depth, flipper length, body mass, sex. Eleven have no sex recorded and two have no measurements."
        turn.blocks = [.prose(turn.answer)]
        turn.model = "Slide Rule 12B"
        turn.state = .finished
        turn.seconds = 6.2
        turn.suggestions = AskSample.penguinQuestions
        controller.model.ask.restore(PersistedConversation(turns: [turn]))
        await Shots.pause(0.4)
        guard second.turnView(turn.id)?.suggestionCountForShots == 3 else { throw Shots.Failure(description: "the answer does not show its three suggestions") }
        try Shots.capture(controller.window, "conversation-suggestions-small\(suffix)", in: options)
    }
}
