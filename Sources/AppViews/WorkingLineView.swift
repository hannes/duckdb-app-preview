// The line that says the app is working, over the Ask input (AskViewController.progressRow:
// this view, then Cancel; AskQueueView is its own row above it). It shows that something is
// going on in two ways, and the words stay readable throughout:
//
//   the mark   three small bars in the accent colour before the text, rising and falling one
//              after the other like a level readout (one second for a rise and a fall, the
//              bars a sixth of a second apart);
//   the sweep  the text is drawn twice, in the secondary label colour as before and, on top,
//              in a stronger colour (the accent colour mixed 60% towards the label colour);
//              the copy on top is seen through a soft band (a gradient mask, half the text
//              wide) that crosses the text from left to right in 1.6 s, then rests 0.6 s.
//
// Contrast: the text under the band is never weaker than the text at rest. At rest it is the
// secondary label colour, as it was (3.8:1 on the window's grey in light mode, 5.1:1 in dark
// mode); the colour of the sweep is at least 4.7:1 in light and 5.9:1 in dark mode for every
// accent colour of macOS (the worst are yellow in light and purple in dark mode), and what is
// between the two is a mix of them (WorkingLineColours, and its test).
//
// With Reduce Motion there is no sweep and the bars stand still at three heights. Nothing here
// draws on a timer: the movement is CAAnimation on layers, which exist only while the line
// says something, is not hidden (itself or a view above it), and its window can be seen
// (occlusionState); otherwise the animations are removed, not paused.
import AppKit
import QuartzCore

/// The arithmetic of the colours: sRGB components 0...1, WCAG contrast.
public struct WorkingLineColours {
    public var red, green, blue: Double
    public init(_ red: Double, _ green: Double, _ blue: Double) { (self.red, self.green, self.blue) = (red, green, blue) }

    /// How much of the label colour is in the colour of the sweep; the rest is the accent colour.
    public static let labelShare = 0.6

    public func mixed(with other: WorkingLineColours, share: Double) -> WorkingLineColours {
        WorkingLineColours(red + (other.red - red) * share, green + (other.green - green) * share, blue + (other.blue - blue) * share)
    }
    /// The colour of the sweep for an accent colour and the label colour (both as they look on the background).
    public static func sweep(accent: WorkingLineColours, label: WorkingLineColours) -> WorkingLineColours {
        accent.mixed(with: label, share: labelShare)
    }
    public var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
    public func contrast(with other: WorkingLineColours) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

@MainActor
public final class WorkingLineView: NSView {
    public static let sweepDuration: CFTimeInterval = 1.6
    public static let sweepRest: CFTimeInterval = 0.6
    public static let pulseDuration: CFTimeInterval = 0.5
    public static let pulseStagger: CFTimeInterval = 1.0 / 6
    /// The heights of the three bars when they stand still (parts of the full height).
    public static let stillHeights: [CGFloat] = [0.5, 1, 0.7]

    /// The colour of the sweep: follows the appearance and the accent colour.
    public static let sweepColour = NSColor(name: nil) { appearance in
        var colour = NSColor.labelColor
        appearance.performAsCurrentDrawingAppearance {
            guard let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB), let label = NSColor.labelColor.usingColorSpace(.sRGB) else { return }
            colour = accent.blended(withFraction: WorkingLineColours.labelShare, of: label) ?? label
        }
        return colour
    }

    private let reduceMotion: () -> Bool
    private let canBeSeen: (NSView) -> Bool
    private let mark = NSView()
    private let bars: [CALayer] = (0..<3).map { _ in CALayer() }
    private let resting: NSTextField
    private let swept: NSTextField
    private let band = CAGradientLayer()
    private var text: String?

    /// `reduceMotion`: the setting of the Mac (asked whenever the line changes). `canBeSeen`:
    /// whether the view's window is on screen and not covered. Both are given by tests.
    public init(size: CGFloat = 12.5,
                reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
                canBeSeen: @escaping (NSView) -> Bool = { $0.window?.occlusionState.contains(.visible) ?? false }) {
        self.reduceMotion = reduceMotion
        self.canBeSeen = canBeSeen
        func label(_ colour: NSColor) -> NSTextField {
            let field = NSTextField(labelWithString: "")
            field.font = .systemFont(ofSize: size)
            field.textColor = colour
            field.lineBreakMode = .byTruncatingTail
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            // The line is read as one thing (below); its parts are not read again.
            field.setAccessibilityElement(false)
            field.cell?.setAccessibilityElement(false)
            return field
        }
        resting = label(.secondaryLabelColor)
        swept = label(Self.sweepColour)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.wantsLayer = true
        mark.setAccessibilityElement(false)
        let (barWidth, barGap, barHeight): (CGFloat, CGFloat, CGFloat) = (2.5, 2, 11)
        for (index, bar) in bars.enumerated() {
            bar.frame = CGRect(x: CGFloat(index) * (barWidth + barGap), y: 0, width: barWidth, height: barHeight)
            bar.cornerRadius = barWidth / 2
            mark.layer?.addSublayer(bar)
        }
        let markWidth = barWidth * 3 + barGap * 2

        swept.wantsLayer = true
        swept.isHidden = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.colors = [CGColor.clear, CGColor.black, CGColor.clear]
        band.locations = Self.bandBefore
        swept.layer?.mask = band

        for view in [mark, resting, swept] { addSubview(view) }
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: leadingAnchor),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: markWidth),
            mark.heightAnchor.constraint(equalToConstant: barHeight),
            resting.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 7),
            resting.trailingAnchor.constraint(equalTo: trailingAnchor),
            resting.topAnchor.constraint(equalTo: topAnchor),
            resting.bottomAnchor.constraint(equalTo: bottomAnchor),
            swept.leadingAnchor.constraint(equalTo: resting.leadingAnchor),
            swept.trailingAnchor.constraint(equalTo: resting.trailingAnchor),
            swept.topAnchor.constraint(equalTo: resting.topAnchor),
            swept.bottomAnchor.constraint(equalTo: resting.bottomAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(surroundingsChanged(_:)), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        colourMark()
        refresh()
    }
    public required init?(coder: NSCoder) { fatalError() }

    /// What is being done ("Thinking…"), or nil when nothing is: then nothing moves.
    public func show(_ text: String?) {
        self.text = text
        resting.stringValue = text ?? ""
        swept.stringValue = text ?? ""
        setAccessibilityLabel(text)
        refresh()
    }

    /// For checks and pictures: whether the line moves now, and the layers that do when it does.
    public var isMoving: Bool { movingLayers.contains { !($0.animationKeys() ?? []).isEmpty } }
    public var movingLayers: [CALayer] { bars + [band] }
    public var shownText: String { resting.stringValue }

    // MARK: when it moves

    public override func viewDidHide() { super.viewDidHide(); refresh() }
    public override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window) }
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { NotificationCenter.default.addObserver(self, selector: #selector(surroundingsChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        refresh()
    }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); colourMark() }
    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.frame = swept.bounds
        CATransaction.commit()
    }

    /// The window was covered or uncovered, or Reduce Motion (or the accent colour) was changed.
    @objc private func surroundingsChanged(_ note: Notification) { colourMark(); refresh() }
    /// For checks: what the notifications above do.
    public func surroundingsChanged() { colourMark(); refresh() }

    private func colourMark() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let colour = NSColor.controlAccentColor.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in bars { bar.backgroundColor = colour }
            CATransaction.commit()
        }
    }

    private static let bandBefore: [NSNumber] = [-0.5, -0.25, 0]
    private static let bandAfter: [NSNumber] = [1, 1.25, 1.5]

    private func refresh() {
        let moves = text != nil && !reduceMotion() && !isHiddenOrHasHiddenAncestor && canBeSeen(self)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard moves else {
            for (bar, height) in zip(bars, Self.stillHeights) {
                bar.removeAllAnimations()
                bar.transform = CATransform3DMakeScale(1, height, 1)
            }
            band.removeAllAnimations()
            swept.isHidden = true
            return
        }
        swept.isHidden = false
        for (index, bar) in bars.enumerated() where bar.animation(forKey: "pulse") == nil {
            bar.transform = CATransform3DIdentity
            let pulse = CABasicAnimation(keyPath: "transform.scale.y")
            pulse.fromValue = 0.3
            pulse.toValue = 1
            pulse.duration = Self.pulseDuration
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // Each bar a little later than the one before it (a phase, so that all start at once).
            pulse.timeOffset = 2 * Self.pulseDuration - Double(index) * Self.pulseStagger
            bar.add(pulse, forKey: "pulse")
        }
        if band.animation(forKey: "sweep") == nil {
            let cross = CABasicAnimation(keyPath: "locations")
            cross.fromValue = Self.bandBefore
            cross.toValue = Self.bandAfter
            cross.duration = Self.sweepDuration
            cross.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let sweep = CAAnimationGroup()
            sweep.animations = [cross]
            sweep.duration = Self.sweepDuration + Self.sweepRest
            sweep.repeatCount = .infinity
            band.add(sweep, forKey: "sweep")
        }
    }
}
