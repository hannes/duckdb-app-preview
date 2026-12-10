// The turns of a conversation, one under the other.
//
// Each turn stands in a frame that this view gives it, as wide as the column and as high as the turn's own
// layout makes it, and only the turns in and near what the scroll view shows have views at all: the others
// keep their place and their height, and their views are made (again) when they are scrolled near. Making
// one takes a few milliseconds; keeping them all took one to two megabytes for every turn.
//
// Why: every view in a window is part of that window's one set of layout constraints, and what that set
// costs grows much faster than the number of views in it. As rows of one stack, the sixtieth turn of a
// conversation took seconds to add, and somewhere after the hundred-and-fiftieth the constraints alone took
// tens of gigabytes. With a dozen turns in the window whatever the length of the conversation, a turn costs
// what a turn costs.
import AppKit

@MainActor
final class AskTurnColumn: NSView {
    /// The frame of one turn, with the turn's view at its top while it is in or near what shows.
    private final class Place: NSView {
        private(set) var content: NSView?
        private let make: () -> NSView
        private let letGo: (NSView) -> Void
        private var observer: NSObjectProtocol?
        var changed: () -> Void = {}
        /// As high as the turn was when it was last laid out; a guess until it has been.
        var height: CGFloat
        var isInstalled: Bool { content != nil }
        override var isFlipped: Bool { true }

        init(height: CGFloat, make: @escaping () -> NSView, letGo: @escaping (NSView) -> Void) {
            self.make = make
            self.letGo = letGo
            self.height = height
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        // For someone who does not see the window, every turn is there: a group that says its question, with
        // the turn's views in it while they are in the window, and one that can be pressed to bring them there.
        var summary: () -> String = { "" }
        var bring: () -> Void = {}
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .group }
        override func accessibilityLabel() -> String? { summary() }
        override func accessibilityHelp() -> String? { isInstalled ? nil : "Press to scroll to this turn" }
        override func accessibilityPerformPress() -> Bool {
            bring()
            return true
        }

        func install() {
            guard content == nil else { return }
            let content = make()
            self.content = content
            content.translatesAutoresizingMaskIntoConstraints = false
            addSubview(content)
            // As high as what it shows needs, and no higher.
            let low = content.heightAnchor.constraint(equalToConstant: 0)
            low.priority = .fittingSizeCompression
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: topAnchor),
                content.leadingAnchor.constraint(equalTo: leadingAnchor),
                content.trailingAnchor.constraint(equalTo: trailingAnchor),
                low,
            ])
            // A turn that changes its height (an answer that arrives, a log that is opened) moves what is under it.
            content.postsFrameChangedNotifications = true
            observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: content, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed() }
            }
        }

        func uninstall() {
            guard let content else { return }
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            self.content = nil
            content.removeFromSuperview()
            letGo(content)
        }
    }

    /// How far above and below what shows a turn's view is kept in the window, in points.
    static let reach: CGFloat = 1_500
    /// The height a turn is given until it has been laid out once.
    static let guessedHeight: CGFloat = 300

    private let spacing: CGFloat
    private var places: [Place] = []
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)
    /// Turns above what shows were laid out and are higher or lower than they were taken to be, by this
    /// much in all: what shows has to move as much, to stay what it is.
    var onChangeAbove: ((CGFloat) -> Void)?

    /// A turn is asked to come into sight (by someone who does not see where it is): its frame, in this view's coordinates.
    var onBring: ((NSRect) -> Void)?

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Conversation" }

    init(spacing: CGFloat) {
        self.spacing = spacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        height.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// How many turns there are, and how many of them have their views in the window now.
    var count: Int { places.count }
    var installedCount: Int { places.filter(\.isInstalled).count }

    /// Which turn stands at `y` (in this view's coordinates), counted from the first; the nearest when none does.
    func index(at y: CGFloat) -> Int? {
        places.firstIndex { $0.frame.maxY > y } ?? (places.isEmpty ? nil : places.count - 1)
    }
    /// The frames of all turns, from the first.
    var frames: [NSRect] { places.map(\.frame) }

    /// Takes away every turn from the one at `index` on.
    func removeTurns(from index: Int) {
        guard index < places.count else { return }
        for place in places[index...] {
            place.uninstall()
            place.removeFromSuperview()
        }
        places.removeSubrange(index...)
        needsLayout = true
    }

    /// One more turn at the end.
    /// - Parameters:
    ///   - make: the turn's view, whenever the turn comes into or near what shows.
    ///   - letGo: that view is out of the window and no longer needed.
    ///   - summary: what the turn is, in a line, for accessibility (its question).
    func append(make: @escaping () -> NSView, letGo: @escaping (NSView) -> Void, summary: @escaping () -> String) {
        let place = Place(height: Self.guessedHeight, make: make, letGo: letGo)
        place.summary = summary
        place.bring = { [weak self, weak place] in
            guard let self, let place else { return }
            self.onBring?(place.frame)
        }
        place.changed = { [weak self] in self?.needsLayout = true }
        place.frame = NSRect(x: 0, y: (places.last?.frame.maxY).map { $0 + spacing } ?? 0, width: bounds.width, height: place.height)
        addSubview(place)
        places.append(place)
        needsLayout = true
    }

    private var held = false

    /// Looks again once nothing stands on the window any more (nothing says when a popover has closed).
    private func watchForTheEnd() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.held else { return }
            if (self.window?.childWindows ?? []).isEmpty { self.needsLayout = true } else { self.watchForTheEnd() }
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let shown = visibleRect
        let near = shown.insetBy(dx: 0, dy: -Self.reach)
        // While something stands on the window (the Columns of a result, a source that is cited: a popover on a
        // button of a turn), no turn leaves it: what is open stays open with what it shows, however far the
        // person scrolls. The turns that are far away go once it has closed.
        let holds = !(window?.childWindows ?? []).isEmpty
        if holds != held {
            held = holds
            if holds { watchForTheEnd() }
        }
        var y: CGFloat = 0
        var above: CGFloat = 0
        for (index, place) in places.enumerated() {
            let was = NSRect(x: 0, y: y, width: width, height: place.height)
            // (Before the scroll view has shown anything, the newest turns are what will show.)
            let wanted = shown.isEmpty ? index >= places.count - 8 : was.intersects(near)
            if wanted {
                place.install()
                if place.frame != was { place.frame = was }
                place.layoutSubtreeIfNeeded()
                place.height = place.content?.frame.height ?? place.height
            } else if !holds {
                place.uninstall()
            }
            if place.height != was.height, was.maxY <= shown.minY { above += place.height - was.height }
            let frame = NSRect(x: 0, y: y, width: width, height: place.height)
            if place.frame != frame { place.frame = frame }
            y = frame.maxY + spacing
        }
        let whole = max(0, y - spacing)
        if height.constant != whole { height.constant = whole }
        if above != 0 { onChangeAbove?(above) }
    }
}
