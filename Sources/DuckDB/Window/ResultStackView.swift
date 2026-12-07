// The stack of a tab's previous results, as a row of cards over the grid: newest first, each
// with what the statement was about, how many rows it returned and when. A click shows that
// result again at once; the first card, "Latest", returns to the live result. The context menu
// of a card runs its statement again, copies or inserts its SQL, pins it, or removes it.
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
    private let latest = ResultCardView()
    private let warning = WorkbenchTheme.label("", size: 10.5, color: .systemOrange)
    private let line = WorkbenchTheme.separator()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = true
        latest.stack = self
        addSubview(latest)
        warning.alignment = .right
        addSubview(warning)
        addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            warning.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            warning.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.list)
        setAccessibilityLabel("Previous results")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ entries: [ResultEntry], viewed: ResultEntry?, hasNewerPreview: Bool, pinsExceedBudget: Bool) {
        while cards.count > entries.count { cards.removeLast().removeFromSuperview() }
        while cards.count < entries.count {
            let card = ResultCardView()
            card.stack = self
            cards.append(card)
            addSubview(card)
        }
        latest.showLatest(isSelected: viewed == nil, hasNewerPreview: hasNewerPreview)
        for (index, entry) in entries.enumerated() {
            cards[index].show(entry, isSelected: entry === viewed)
        }
        warning.stringValue = pinsExceedBudget ? "Pinned results exceed the limit for kept results" : ""
        warning.isHidden = !pinsExceedBudget
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 8
        let height = bounds.height - 9
        for card in [latest] + cards {
            let width = card.preferredWidth
            card.frame = NSRect(x: x, y: 4, width: width, height: height)
            x += width + 5
        }
    }

    fileprivate func chosen(_ card: ResultCardView) {
        choose?(card === latest ? nil : card.entry)
    }

    fileprivate func menu(for card: ResultCardView) -> NSMenu? {
        guard let entry = card.entry else { return menu(for: NSEvent()) }
        let menu = NSMenu()
        func add(_ title: String, _ action: ResultStackAction, enabled: Bool = true) {
            let item = ClosureMenuItem(title: title) { [weak self] in self?.perform?(action, entry) }
            item.isEnabled = enabled
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        add("Run Again", .rerun)
        add("Copy SQL", .copySQL)
        add("Insert SQL into Editor", .insertSQL)
        menu.addItem(.separator())
        add(entry.isPinned ? "Unpin" : "Pin", .togglePin, enabled: !entry.isExpired)
        add("Remove", .remove)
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

    func show(_ entry: ResultEntry, isSelected: Bool) {
        self.entry = entry
        title = entry.title
        detail = "\(entry.summary) · \(Self.timeFormatter.string(from: entry.date))"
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
        setAccessibilityLabel("\(entry.title), \(entry.summary), \(Self.timeFormatter.string(from: entry.date))" + (entry.isPinned ? ", pinned" : "") + (isSelected ? ", shown" : ""))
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
}
