// The stack of a tab's previous results, as a row of cards over the grid: newest first, each
// with what the statement was about, how many rows it returned and when. A click shows that
// result again at once; the first card, "Latest", returns to the live result. The context menu
// of a card runs its statement again, copies or inserts its SQL, pins it, or removes it.
//
// Only the cards that fit wholly are drawn (`ResultStrip.fit`): the button at the end of the
// strip opens the list of all entries, and says how many of them have no card.
import AppKit
import DuckDBEngine
import Workbench

enum ResultStackAction {
    case rerun, copySQL, insertSQL, togglePin, remove
}

/// "Clear Results" of the strip (all but the pinned ones), and with ⌥ held "Clear All Including Pinned".
enum ResultStackClear {
    case unpinned, all
}

final class ResultStackView: NSView {
    static let height: CGFloat = 40
    /// What the button at the end of the strip is called, and the list in the Query menu.
    static let listTitle = "Earlier Results"
    static let pinsWarning = "Pinned results exceed the limit for kept results"
    var choose: ((ResultEntry?) -> Void)?
    var perform: ((ResultStackAction, ResultEntry) -> Void)?
    var clear: ((ResultStackClear) -> Void)?

    /// The two ways to clear, the second as the ⌥ alternate of the first.
    private func addClearItems(to menu: NSMenu) {
        menu.addItem(ClosureMenuItem(title: "Clear Results") { [weak self] in self?.clear?(.unpinned) })
        let all = ClosureMenuItem(title: "Clear All Including Pinned") { [weak self] in self?.clear?(.all) }
        all.isAlternate = true
        all.keyEquivalentModifierMask = [.option]
        menu.addItem(all)
    }

    /// A right click on the strip beside the cards.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        addClearItems(to: menu)
        return menu
    }
    private var cards: [ResultCardView] = []
    private var entries: [ResultEntry] = []
    private var rows: [ResultListRow] = []
    private var viewed: ResultEntry?
    private var pinsExceedBudget = false
    private let latest = ResultCardView()
    private let warning = WorkbenchTheme.label("", size: 10.5, color: .systemOrange)
    /// The warning where there is no room for its sentence.
    private let warningMark = NSImageView(image: WorkbenchTheme.symbol("exclamationmark.triangle.fill", ResultStackView.pinsWarning, size: 11))
    private let listButton = ResultStackView.makeListButton()
    /// A button like the one in the strip, to ask how wide it is with a number beside it.
    private let gauge = ResultStackView.makeListButton()
    private var buttonWidths: [Int: CGFloat] = [:]
    private let line = WorkbenchTheme.separator()
    /// What the strip shows now: for the pictures tool and its checks.
    private(set) var fit = ResultStripFit(shown: [], hidden: 0, viewedIsHidden: false)

    private static func makeListButton() -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.image = WorkbenchTheme.symbol("ellipsis.circle", listTitle, size: 13)
        button.imagePosition = .imageLeading
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.controlSize = .small
        button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        button.setButtonType(.momentaryPushIn)
        return button
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true
        latest.stack = self
        addSubview(latest)
        for view in [warning, warningMark] {
            view.translatesAutoresizingMaskIntoConstraints = true
            view.isHidden = true
            addSubview(view)
        }
        warning.alignment = .right
        warning.stringValue = Self.pinsWarning
        warningMark.contentTintColor = .systemOrange
        warningMark.toolTip = Self.pinsWarning
        listButton.target = self
        listButton.action = #selector(showList(_:))
        listButton.setAccessibilityLabel(Self.listTitle)
        listButton.setAccessibilityRole(.menuButton)
        addSubview(listButton)
        addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityRole(.list)
        setAccessibilityLabel("Previous results")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// `rows` are the lines of the list, one for each of `entries` (`ResultHistory.listRows`).
    func show(_ entries: [ResultEntry], rows: [ResultListRow], viewed: ResultEntry?, hasNewerPreview: Bool, pinsExceedBudget: Bool) {
        while cards.count > entries.count { cards.removeLast().removeFromSuperview() }
        while cards.count < entries.count {
            let card = ResultCardView()
            card.stack = self
            cards.append(card)
            addSubview(card)
        }
        self.entries = entries
        self.rows = rows
        self.viewed = viewed
        self.pinsExceedBudget = pinsExceedBudget
        latest.showLatest(isSelected: viewed == nil, hasNewerPreview: hasNewerPreview)
        for (index, entry) in entries.enumerated() {
            cards[index].show(entry, isSelected: entry === viewed, time: rows.indices.contains(index) ? rows[index].time : nil)
        }
        needsLayout = true
    }

    private func buttonWidth(hidden: Int) -> CGFloat {
        if let width = buttonWidths[hidden] { return width }
        gauge.title = Self.buttonTitle(hidden: hidden)
        let width = ceil(gauge.fittingSize.width)
        buttonWidths[hidden] = width
        return width
    }

    private static func buttonTitle(hidden: Int) -> String { hidden > 0 ? "+\(hidden)" : "" }

    /// The cards that fit are placed from the left, the button at the right end; a card that
    /// does not fit wholly is not there. Called again whenever the strip changes its width.
    override func layout() {
        super.layout()
        let leading: CGFloat = 8, spacing: CGFloat = 5, trailing: CGFloat = 2, markWidth: CGFloat = 20
        let height = bounds.height - 9
        // "Latest" is always there; in a strip that is narrower than it, with a shorter text.
        let latestWidth = max(0, min(latest.preferredWidth, bounds.width - leading - spacing - buttonWidth(hidden: entries.count) - trailing))
        latest.frame = NSRect(x: leading, y: 4, width: latestWidth, height: height)
        let widths = cards.map(\.preferredWidth)
        let room = bounds.width - leading - latestWidth - trailing - (pinsExceedBudget ? markWidth : 0)
        fit = ResultStrip.fit(width: Double(room), cards: widths.map(Double.init), viewed: entries.firstIndex { $0 === viewed }, spacing: Double(spacing)) { Double(buttonWidth(hidden: $0)) }
        for card in cards { card.isHidden = true }
        var x = leading + latestWidth
        for index in fit.shown {
            cards[index].frame = NSRect(x: x + spacing, y: 4, width: widths[index], height: height)
            cards[index].isHidden = false
            x += spacing + widths[index]
        }

        let title = Self.buttonTitle(hidden: fit.hidden)
        if listButton.title != title { listButton.title = title }
        // No card for the result on screen: the button that leads to it has the accent colour.
        listButton.contentTintColor = fit.viewedIsHidden ? .controlAccentColor : nil
        var help = fit.hidden == 0 ? "All earlier results of this tab" : fit.hidden == 1 ? "All earlier results of this tab: 1 has no card here" : "All earlier results of this tab: \(fit.hidden) have no card here"
        if fit.viewedIsHidden { help += ", the one shown among them" }
        listButton.toolTip = help
        let buttonSize = NSSize(width: buttonWidth(hidden: fit.hidden), height: listButton.fittingSize.height)
        let buttonX = bounds.width - trailing - buttonSize.width
        listButton.frame = NSRect(x: buttonX, y: 4 + (height - buttonSize.height) / 2, width: buttonSize.width, height: buttonSize.height)
        listButton.isHidden = entries.isEmpty

        // The warning: its sentence where there is room between the cards and the button, else its mark.
        let sentence = warning.fittingSize
        let hasRoom = buttonX - 12 - sentence.width >= x + 12
        warning.isHidden = !pinsExceedBudget || !hasRoom
        warningMark.isHidden = !pinsExceedBudget || hasRoom
        warning.frame = NSRect(x: buttonX - 12 - sentence.width, y: 4 + (height - sentence.height) / 2, width: sentence.width, height: sentence.height)
        let mark = warningMark.fittingSize
        warningMark.frame = NSRect(x: buttonX - markWidth + (markWidth - mark.width) / 2, y: 4 + (height - mark.height) / 2, width: mark.width, height: mark.height)
    }

    // MARK: the list of all entries

    /// One menu item for each entry, newest first: its title as on the card, what it returned
    /// and when; a pin before the kept ones, a check mark at the one on screen, and the ones
    /// whose rows were given back in grey. Choosing one is a click on its card.
    ///
    /// Each line has a menu of its own with everything that can be done with the entry (Show first, which is what a
    /// click on the line does): the keyboard and VoiceOver reach it there, and so does an entry that has no card.
    static func listItems(for entries: [ResultEntry], rows: [ResultListRow], choose: @escaping (ResultEntry) -> Void,
                          perform: ((ResultStackAction, ResultEntry) -> Void)? = nil) -> [NSMenuItem] {
        let pin = WorkbenchTheme.symbol("pin.fill", "pinned", size: 10, weight: .medium)
        pin.isTemplate = true
        // (An image of the same size where there is no pin: the titles stand in one line.)
        let noPin = NSImage(size: pin.size)
        return zip(entries, rows).map { entry, row in
            let item = ClosureMenuItem(title: row.text) { choose(entry) }
            item.state = row.isViewed ? .on : .off
            item.image = row.isPinned ? pin : noPin
            item.toolTip = entry.sql
            if row.isExpired {
                item.attributedTitle = NSAttributedString(string: row.text, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.disabledControlTextColor])
            }
            item.setAccessibilityTitle(row.spoken)
            if let perform {
                let menu = NSMenu(title: row.title)
                menu.autoenablesItems = false
                menu.addItem(ClosureMenuItem(title: "Show") { choose(entry) })
                menu.addItem(.separator())
                for item in entryItems(for: entry, perform: perform) { menu.addItem(item) }
                item.submenu = menu
            }
            return item
        }
    }

    /// What can be done with an entry, in the order of a card's menu, with the title each has in a menu.
    static func actions(for entry: ResultEntry) -> [(title: String, action: ResultStackAction, isEnabled: Bool, startsGroup: Bool)] {
        [("Run Again", .rerun, true, false), ("Copy SQL", .copySQL, true, false), ("Insert SQL into Editor", .insertSQL, true, false),
         (entry.isPinned ? "Unpin" : "Pin", .togglePin, !entry.isExpired, true), ("Remove", .remove, true, false)]
    }

    static func entryItems(for entry: ResultEntry, perform: @escaping (ResultStackAction, ResultEntry) -> Void) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        for (title, action, isEnabled, startsGroup) in actions(for: entry) {
            if startsGroup { items.append(.separator()) }
            let item = ClosureMenuItem(title: title) { perform(action, entry) }
            item.isEnabled = isEnabled
            items.append(item)
        }
        return items
    }

    /// The menu of the button: every entry, then the two ways to clear.
    func listMenu() -> NSMenu {
        let menu = NSMenu(title: Self.listTitle)
        menu.autoenablesItems = false
        if pinsExceedBudget {
            let note = NSMenuItem(title: Self.pinsWarning, action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
            menu.addItem(.separator())
        }
        for item in Self.listItems(for: entries, rows: rows, choose: { [weak self] entry in self?.choose?(entry) },
                                   perform: { [weak self] action, entry in self?.perform?(action, entry) }) { menu.addItem(item) }
        menu.addItem(.separator())
        addClearItems(to: menu)
        return menu
    }

    @objc private func showList(_ sender: NSButton) {
        listMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 5), in: sender)
    }

    /// The titles of the cards that are drawn, "Latest" first: for the pictures tool.
    var shownTitlesForShots: [String] { ["Latest"] + fit.shown.map { entries[$0].title } }
    /// Whether every card that is drawn lies wholly inside the strip and before the button.
    var cardsAreWhollyShownForShots: Bool {
        ([latest] + cards).filter { !$0.isHidden }.allSatisfy { $0.frame.minX >= 0 && $0.frame.maxX <= listButton.frame.minX && $0.frame.width >= $0.preferredWidth }
    }
    var listButtonForShots: NSButton { listButton }
    /// For checks: the actions VoiceOver is given for each card, and one of them done.
    var cardActionNamesForChecks: [[String]] { cards.map { ($0.accessibilityCustomActions() ?? []).map(\.name) } }
    func performCardActionForChecks(_ name: String, card: Int) {
        _ = cards[card].accessibilityCustomActions()?.first { $0.name == name }?.handler?()
    }
    fileprivate func performed(_ action: ResultStackAction, _ entry: ResultEntry) { perform?(action, entry) }
    /// For checks: the second line of each card and what each card is called for VoiceOver, newest first.
    var cardDetailsForChecks: [String] { cards.map(\.detailForChecks) }
    var cardLabelsForChecks: [String] { cards.map { $0.accessibilityLabel() ?? "" } }

    fileprivate func chosen(_ card: ResultCardView) {
        choose?(card === latest ? nil : card.entry)
    }

    fileprivate func menu(for card: ResultCardView) -> NSMenu? {
        guard let entry = card.entry else { return menu(for: NSEvent()) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in Self.entryItems(for: entry, perform: { [weak self] action, entry in self?.perform?(action, entry) }) { menu.addItem(item) }
        menu.addItem(.separator())
        // The seam for comparing two results (M2).
        let compare = NSMenuItem(title: "Compare with Latest", action: nil, keyEquivalent: "")
        compare.isEnabled = false
        menu.addItem(compare)
        menu.addItem(.separator())
        addClearItems(to: menu)
        return menu
    }
}

/// A menu item that calls a closure.
final class ClosureMenuItem: NSMenuItem {
    private let body: () -> Void
    init(title: String, _ body: @escaping () -> Void) {
        self.body = body
        super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire(_ sender: Any?) { body() }
}

final class ResultCardView: NSView {
    weak var stack: ResultStackView?
    private(set) var entry: ResultEntry?
    private var title = ""
    private var detail = ""
    var detailForChecks: String { detail }
    private var symbol: String?
    private var symbolColor = NSColor.secondaryLabelColor
    private var isSelected = false
    private var isDimmed = false
    private var isPinned = false
    private static let titleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override var isFlipped: Bool { true }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    func showLatest(isSelected: Bool, hasNewerPreview: Bool) {
        entry = nil
        title = "Latest"
        detail = hasNewerPreview ? "new preview" : "live"
        symbol = hasNewerPreview ? "circle.fill" : "bolt.fill"
        symbolColor = hasNewerPreview ? .controlAccentColor : .secondaryLabelColor
        self.isSelected = isSelected
        isDimmed = false
        isPinned = false
        toolTip = "The live result: previews as you type, and the last run"
        setAccessibilityLabel("Latest result" + (hasNewerPreview ? ", a new preview is available" : ""))
        needsDisplay = true
    }

    /// `time`: when it was made, as its line in the list says it (with the day, for a result of another day).
    func show(_ entry: ResultEntry, isSelected: Bool, time: String? = nil) {
        self.entry = entry
        title = entry.title
        let time = time ?? Self.timeFormatter.string(from: entry.date)
        detail = "\(entry.summary) · \(time)"
        switch entry.content {
        case .failed: symbol = "exclamationmark.triangle.fill"; symbolColor = .systemRed
        case .expired: symbol = "clock.arrow.circlepath"; symbolColor = .tertiaryLabelColor
        case .message: symbol = "checkmark.circle"; symbolColor = .secondaryLabelColor
        case .rows: symbol = entry.origin == .preview ? "bolt" : "tablecells"; symbolColor = .secondaryLabelColor
        }
        self.isSelected = isSelected
        isDimmed = entry.isExpired
        isPinned = entry.isPinned
        toolTip = entry.sql
        setAccessibilityLabel("\(entry.title), \(entry.summary), \(time)" + (entry.isPinned ? ", pinned" : "") + (isSelected ? ", shown" : ""))
        needsDisplay = true
    }

    var preferredWidth: CGFloat {
        let titleWidth = (title as NSString).size(withAttributes: [.font: Self.titleFont]).width
        let detailWidth = (detail as NSString).size(withAttributes: [.font: Self.detailFont]).width
        return min(190, ceil(max(titleWidth, detailWidth)) + 34 + (isPinned ? 14 : 0))
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            shape.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
        } else {
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            shape.fill()
            NSColor.separatorColor.setStroke()
        }
        shape.lineWidth = isSelected ? 1 : 0.5
        shape.stroke()
        if let symbol {
            let image = WorkbenchTheme.symbol(symbol, "", size: 11, weight: .medium)
            let tinted = image.copy() as! NSImage
            tinted.isTemplate = true
            let size = tinted.size
            let rect = NSRect(x: 8, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            tinted.lockFocus()
            symbolColor.set()
            NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: isDimmed ? 0.6 : 1, respectFlipped: true, hints: nil)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let x: CGFloat = 26, width = bounds.width - x - 8 - (isPinned ? 14 : 0)
        (title as NSString).draw(with: NSRect(x: x, y: 2.5, width: width, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                 attributes: [.font: Self.titleFont, .foregroundColor: isDimmed ? NSColor.tertiaryLabelColor : NSColor.labelColor, .paragraphStyle: style])
        (detail as NSString).draw(with: NSRect(x: x, y: 16.5, width: width, height: 12), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                  attributes: [.font: Self.detailFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
        if isPinned {
            let pin = WorkbenchTheme.symbol("pin.fill", "pinned", size: 9, weight: .medium)
            pin.draw(in: NSRect(x: bounds.maxX - 8 - pin.size.width, y: 5, width: pin.size.width, height: pin.size.height), from: .zero, operation: .sourceOver, fraction: 0.7, respectFlipped: true, hints: nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        stack?.chosen(self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        stack?.menu(for: self)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool {
        stack?.chosen(self)
        return true
    }

    /// For VoiceOver (the actions rotor): what the card's menu has for a pointer.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let entry else { return nil }
        return ResultStackView.actions(for: entry).filter(\.isEnabled).map { item in
            NSAccessibilityCustomAction(name: item.title) { [weak self] in
                guard let self, let stack = self.stack, self.entry === entry else { return false }
                stack.performed(item.action, entry)
                return true
            }
        }
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = stack?.menu(for: self) else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 4), in: self)
        return true
    }
}
