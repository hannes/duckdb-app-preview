// A chart in a window: draws a compiled scene, compiles it again when its size or the
// appearance changes, shows what is under the pointer, and describes itself to VoiceOver.
// It knows nothing of specs: whoever owns it supplies a closure that compiles for given
// options (container size, text measuring, colours).
import Accessibility
import AppKit
import VegaLite

public final class ChartView: NSView, AXChart {
    public typealias Compile = (ChartOptions) -> Result<Scene, any Error>

    /// Compiles the chart for the options the view passes (its size as the container, AppKit's
    /// text measuring, the system's colours for its appearance). Setting it draws anew.
    public var compile: Compile? {
        didSet { needsCompile = true; needsLayout = true; needsDisplay = true }
    }

    /// The scene on screen; `nil` before the first compile and when compiling failed.
    public private(set) var scene: Scene?
    /// What compiling said went wrong; drawn in place of the chart.
    public private(set) var failure: String?
    /// The options of the last compile.
    public private(set) var lastOptions: ChartOptions?
    /// How many times the closure was called.
    public private(set) var compileCount = 0
    /// The item under the pointer.
    public private(set) var hovered: HitTarget?
    /// How far from an item the pointer may be and still mean it.
    public var hoverDistance = 24.0
    /// Called after every compile: the scene (or the failure) is another one.
    public var onSceneChange: (() -> Void)?

    private var needsCompile = true
    private var compiledSize = NSSize(width: -1, height: -1)
    private var hitTester: SceneHitTester?
    private let renderer = SceneRenderer()
    private let readout = ChartReadoutView()
    private var tracking: NSTrackingArea?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        readout.isHidden = true
        addSubview(readout)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize {
        guard let scene else { return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
        return NSSize(width: scene.width.rounded(.up), height: scene.height.rounded(.up))
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize != compiledSize { needsCompile = true; needsDisplay = true }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsCompile = true
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        refresh()
    }

    /// Compiles if the size, the appearance or the closure changed since the last time.
    /// Several changes before the next layout or draw make one compile.
    public func refresh() {
        guard needsCompile else { return }
        needsCompile = false
        compiledSize = bounds.size
        guard let compile else { scene = nil; failure = nil; hitTester = nil; return }
        var options = ChartOptions()
        options.measurer = AppKitTextMeasurer()
        options.theme = ChartTheme.system(for: effectiveAppearance)
        options.labelSeparation = 10
        if bounds.width > 0 { options.containerWidth = Double(bounds.width) }
        if bounds.height > 0 { options.containerHeight = Double(bounds.height) }
        lastOptions = options
        compileCount += 1
        let before = intrinsicContentSize
        switch compile(options) {
        case .success(let scene):
            self.scene = scene
            failure = nil
            hitTester = SceneHitTester(scene: scene, geometry: renderer.geometry)
        case .failure(let error):
            scene = nil
            hitTester = nil
            failure = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        setHovered(nil, at: .zero)
        setAccessibilityLabel(scene?.summary ?? failure)
        if intrinsicContentSize != before { invalidateIntrinsicContentSize() }
        needsDisplay = true
        onSceneChange?()
    }

    /// Where the scene's corner is in the view: centred across when the view is wider, at the top.
    public var sceneOrigin: NSPoint {
        guard let scene else { return .zero }
        return NSPoint(x: max(0, ((bounds.width - CGFloat(scene.width)) / 2).rounded(.down)), y: 0)
    }

    public override func draw(_ dirtyRect: NSRect) {
        refresh()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard let scene else {
            if let failure { drawFailure(failure) }
            return
        }
        let origin = sceneOrigin
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        renderer.draw(scene, in: context)
        if let hovered { drawHighlight(hovered, in: context) }
        context.restoreGState()
    }

    private func drawFailure(_ text: String) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        (text as NSString).draw(with: bounds.insetBy(dx: 8, dy: 6), options: [.usesLineFragmentOrigin], attributes: attributes)
    }

    private func drawHighlight(_ target: HitTarget, in context: CGContext) {
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)?.cgColor ?? NSColor.systemBlue.cgColor
        context.saveGState()
        context.setStrokeColor(accent)
        context.setLineWidth(2)
        let b = target.bounds
        switch target.markType {
        case .line, .area:
            let dot = CGRect(x: target.centerX - 4, y: target.centerY - 4, width: 8, height: 8)
            context.setFillColor(accent)
            context.fillEllipse(in: dot)
            context.setStrokeColor(NSColor.textBackgroundColor.cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: dot)
        case .symbol:
            let r = max(b.width, b.height) / 2 + 2
            context.strokeEllipse(in: CGRect(x: target.centerX - r, y: target.centerY - r, width: 2 * r, height: 2 * r))
        default:
            context.stroke(CGRect(x: b.x1, y: b.y1, width: b.width, height: b.height).insetBy(dx: -1, dy: -1))
        }
        context.restoreGState()
    }

    // MARK: hover

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseMoved(with event: NSEvent) {
        hover(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        setHovered(nil, at: .zero)
    }

    /// The item a point of the view means, as hover and (later) a click take it.
    public func target(at point: NSPoint) -> HitTarget? {
        let origin = sceneOrigin
        return hitTester?.nearest(toX: Double(point.x - origin.x), y: Double(point.y - origin.y), maxDistance: hoverDistance)
    }

    /// What moving the pointer to a point of the view does: the nearest item is marked and
    /// read out beside the pointer; none near, and both go away.
    public func hover(at point: NSPoint) {
        refresh()
        setHovered(target(at: point), at: point)
    }

    /// The lines the readout shows; empty while it is hidden.
    public var readoutLines: [String] { readout.isHidden ? [] : readout.lines }

    private func setHovered(_ target: HitTarget?, at point: NSPoint) {
        let changed = target != hovered
        hovered = target
        if let target, !target.lines.isEmpty {
            if changed || readout.isHidden { readout.lines = target.lines }
            let size = readout.fittingSize
            var x = point.x + 12, y = point.y + 14
            if x + size.width > bounds.width - 2 { x = point.x - 12 - size.width }
            if y + size.height > bounds.height - 2 { y = point.y - 10 - size.height }
            readout.frame = NSRect(x: max(2, x), y: max(2, y), width: size.width, height: size.height)
            readout.isHidden = false
        } else {
            readout.isHidden = true
        }
        if changed { needsDisplay = true }
    }

    // MARK: accessibility

    public var accessibilityChartDescriptor: AXChartDescriptor? {
        get { scene.flatMap { ChartView.chartDescriptor(for: $0, hitTester: hitTester) } }
        set {}
    }

    /// The chart for VoiceOver's audio graph and data table: one series for every mark (every
    /// line of a line chart), its points the items' values of the x and y fields. `nil` when
    /// the scene does not say which fields those are, or y is not a number.
    public static func chartDescriptor(for scene: Scene, hitTester: SceneHitTester? = nil) -> AXChartDescriptor? {
        guard let encoding = scene.encoding, let x = encoding.x, let y = encoding.y else { return nil }
        // A horizontal bar chart has the number on x: the description puts it on y either way.
        let (category, value) = y.isNumeric ? (x, y) : (x.isNumeric ? (y, x) : (x, y))
        guard value.isNumeric else { return nil }
        let targets = (hitTester ?? SceneHitTester(scene: scene)).targets
        var order: [[Int]] = [], groups: [[Int]: [HitTarget]] = [:]
        for t in targets {
            if groups[t.markPath] == nil { order.append(t.markPath) }
            groups[t.markPath, default: []].append(t)
        }
        func label(_ v: DataValue) -> String {
            if case .date(let ms) = v { return D3TimeFormat().string(ms, "%Y-%m-%d %H:%M").replacingOccurrences(of: " 00:00", with: "") }
            return v.text
        }
        var series: [AXDataSeriesDescriptor] = []
        var categories: [String] = [], seen = Set<String>()
        var xs: [Double] = [], ys: [Double] = []
        for (k, key) in order.enumerated() {
            var points: [AXDataPoint] = []
            for t in groups[key] ?? [] {
                guard let datum = t.datum, let yv = datum[value.field]?.number, let xv = datum[category.field] else { continue }
                ys.append(yv)
                if category.isNumeric, let n = xv.number, !{ if case .date = xv { return true }; return false }() {
                    xs.append(n)
                    points.append(AXDataPoint(x: n, y: yv))
                } else {
                    let name = label(xv)
                    if seen.insert(name).inserted { categories.append(name) }
                    points.append(AXDataPoint(x: name, y: yv))
                }
            }
            guard !points.isEmpty else { continue }
            let isLine = groups[key]?.first.map { $0.markType == .line || $0.markType == .area } ?? false
            series.append(AXDataSeriesDescriptor(name: order.count > 1 ? "Series \(k + 1)" : value.title, isContinuous: isLine, dataPoints: points))
        }
        guard !series.isEmpty, let lo = ys.min(), let hi = ys.max() else { return nil }
        let xAxis: AXDataAxisDescriptor
        if categories.isEmpty, let xlo = xs.min(), let xhi = xs.max() {
            xAxis = AXNumericDataAxisDescriptor(title: category.title, range: xlo...max(xhi, xlo), gridlinePositions: []) { JSONValue.number($0).text() }
        } else {
            xAxis = AXCategoricalDataAxisDescriptor(title: category.title, categoryOrder: categories)
        }
        let yAxis = AXNumericDataAxisDescriptor(title: value.title, range: min(lo, 0)...max(hi, min(lo, 0)), gridlinePositions: []) { JSONValue.number($0).text() }
        return AXChartDescriptor(title: scene.summary.isEmpty ? nil : scene.summary, summary: scene.notes.isEmpty ? nil : scene.notes.joined(separator: " "),
                                 xAxis: xAxis, yAxis: yAxis, additionalAxes: [], series: series)
    }
}

/// The small box beside the pointer that says what the item under it is.
final class ChartReadoutView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")

    var lines: [String] = [] {
        didSet { label.stringValue = lines.joined(separator: "\n"); needsLayout = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 0.5
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .labelColor
        label.isSelectable = false
        label.maximumNumberOfLines = 12
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = true
        addSubview(label)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    override var isFlipped: Bool { true }

    // The pointer goes through it to the chart.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    override var fittingSize: NSSize {
        let size = label.sizeThatFits(NSSize(width: 280, height: 400))
        return NSSize(width: size.width.rounded(.up) + 12, height: size.height.rounded(.up) + 8)
    }

    override func layout() {
        super.layout()
        // (Before the box has a size, the rectangle inside its margins is the one that stands for "none", which
        // lies at infinity: as a frame it gave the layout a constant past its limits, logged at every start.)
        let inside = bounds.insetBy(dx: 6, dy: 4)
        label.frame = inside.isNull || inside.isInfinite ? .zero : inside
    }
}
