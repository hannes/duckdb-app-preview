// The turns of a conversation, one under the other.
//
// Each turn stands in a frame that this view gives it, as wide as the column and as high as the turn's own
// layout makes it, and only the turns in and near what the scroll view shows are in the window at all: the
// others keep their place and their height, and their views wait outside it until they are scrolled near.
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
        let content: NSView
        /// As high as the turn was when it was last laid out; a guess until it has been.
        var height: CGFloat
        var isInstalled: Bool { content.superview === self }
        override var isFlipped: Bool { true }

        init(_ content: NSView, height: CGFloat) {
            self.content = content
            self.height = height
            super.init(frame: .zero)
            content.translatesAutoresizingMaskIntoConstraints = false
            content.postsFrameChangedNotifications = true
        }
        required init?(coder: NSCoder) { fatalError() }

        func install() {
            guard !isInstalled else { return }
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
        }

        func uninstall() {
            guard isInstalled else { return }
            content.removeFromSuperview()
        }
    }

    /// How far above and below what shows a turn's view is kept in the window, in points.
    static let reach: CGFloat = 1_500
    /// The height a turn is given until it has been laid out once.
    static let guessedHeight: CGFloat = 300

    private let spacing: CGFloat
    private var places: [Place] = []
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)
    private var observers: [ObjectIdentifier: NSObjectProtocol] = [:]
    /// Turns above what shows were laid out and are higher or lower than they were taken to be, by this
    /// much in all: what shows has to move as much, to stay what it is.
    var onChangeAbove: ((CGFloat) -> Void)?

    override var isFlipped: Bool { true }

    init(spacing: CGFloat) {
        self.spacing = spacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        height.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The turns' views, from the first (in the window or not).
    var turnViews: [NSView] { places.map(\.content) }
    /// How many of them are in the window now.
    var installedCount: Int { places.filter(\.isInstalled).count }

    /// Where a turn's view stands, in this view's coordinates.
    func frame(of view: NSView) -> NSRect? { places.first { $0.content === view }?.frame }

    /// Takes away every view from the one at `index` on.
    func removeViews(from index: Int) {
        guard index < places.count else { return }
        for place in places[index...] {
            if let observer = observers.removeValue(forKey: ObjectIdentifier(place.content)) { NotificationCenter.default.removeObserver(observer) }
            place.uninstall()
            place.removeFromSuperview()
        }
        places.removeSubrange(index...)
        needsLayout = true
    }

    func append(_ view: NSView) {
        let place = Place(view, height: Self.guessedHeight)
        place.frame = NSRect(x: 0, y: (places.last?.frame.maxY).map { $0 + spacing } ?? 0, width: bounds.width, height: place.height)
        addSubview(place)
        places.append(place)
        // A turn that changes its height (an answer that arrives, a log that is opened) moves what is under it.
        observers[ObjectIdentifier(view)] = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsLayout = true }
        }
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
                place.height = place.content.frame.height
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
