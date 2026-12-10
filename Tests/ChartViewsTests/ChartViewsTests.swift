// Drawing a compiled chart (Sources/ChartViews) and finding what is under a point
// (Sources/VegaLite/Scene/HitTest.swift), with scenes built by hand: no spec, no compile step.
// Pictures are drawn into bitmaps and single pixels looked at; the view is in a window that
// is never shown.
import AppKit
import Testing
@testable import ChartViews
import VegaLite

/// A bitmap's pixels as (r, g, b, a) of 0...255, y down, at `scale` pixels to the point.
struct Pixels {
    var width: Int, height: Int, scale: Double
    var bytes: [UInt8]

    init(_ image: CGImage, scale: Double) {
        width = image.width
        height = image.height
        self.scale = scale
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// The pixel at a point of the picture (points, y down).
    func at(_ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int, a: Int) {
        let px = min(width - 1, max(0, Int(x * scale))), py = min(height - 1, max(0, Int(y * scale)))
        let i = (py * width + px) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
    }

    /// Whether any pixel of the box differs from the given colour by more than a little.
    func hasInk(in box: CGRect, otherThan c: (Int, Int, Int)) -> Bool {
        for y in stride(from: Double(box.minY), to: Double(box.maxY), by: 1 / scale) {
            for x in stride(from: Double(box.minX), to: Double(box.maxX), by: 1 / scale) {
                let p = at(x, y)
                if p.a > 40, abs(p.r - c.0) + abs(p.g - c.1) + abs(p.b - c.2) > 90 { return true }
            }
        }
        return false
    }
}

func near(_ p: (r: Int, g: Int, b: Int, a: Int), _ r: Int, _ g: Int, _ b: Int, tolerance: Int = 6) -> Bool {
    abs(p.r - r) <= tolerance && abs(p.g - g) <= tolerance && abs(p.b - b) <= tolerance
}

func rule(_ x: Double, _ y: Double, x2: Double? = nil, y2: Double? = nil, stroke: String) -> SceneItem {
    var i = SceneItem(x: x, y: y)
    i.x2 = x2; i.y2 = y2; i.stroke = .color(stroke); i.strokeWidth = 1
    return i
}

func label(_ text: String, _ x: Double, _ y: Double, align: String, baseline: String, fill: String, angle: Double? = nil, size: Double = 10, bold: Bool = false) -> SceneItem {
    var i = SceneItem(x: x, y: y)
    i.text = text; i.align = align; i.baseline = baseline; i.fill = .color(fill); i.angle = angle; i.fontSize = size; i.font = "sans-serif"
    if bold { i.fontWeight = "bold" }
    return i
}

/// Three bars (Mon 10, Tue 30, Wed 20) on a plot of 120 × 100 at (40, 10) in a picture of
/// 180 × 150, with a left and a bottom axis, as the compile step would lay it out.
func barScene(theme: ChartTheme = .vega) -> Scene {
    let days = ["Mon", "Tue", "Wed"], values = [10.0, 30, 20]
    var bars: [SceneItem] = []
    for (k, v) in values.enumerated() {
        var b = SceneItem(x: 5 + Double(k) * 40, y: 100 - v * 3)
        b.width = 30; b.height = v * 3; b.fill = .color(theme.mark)
        b.datum = ["day": .string(days[k]), "orders": .number(v)]
        b.description = "day: \(days[k]); orders: \(JSONValue.number(v).text())"
        bars.append(b)
    }
    var left = SceneItem(x: 0.5, y: 0.5)
    left.marks = [
        SceneMark(type: .rule, role: "axis-tick", items: [0, 50, 100].map { rule(0, $0, x2: -5, stroke: theme.axis) }),
        SceneMark(type: .text, role: "axis-label", items: [("30", 10.0), ("0", 100.0)].map { label($0.0, -7, $0.1, align: "right", baseline: "middle", fill: theme.text) }),
        SceneMark(type: .rule, role: "axis-domain", items: [rule(0, 100, y2: 0, stroke: theme.axis)]),
        SceneMark(type: .text, role: "axis-title", items: [label("orders", -30, 50, align: "center", baseline: "bottom", fill: theme.text, angle: -90, size: 11, bold: true)]),
    ]
    var leftAxis = SceneMark(type: .group, role: "axis", items: [left])
    leftAxis.orient = "left"
    var bottom = SceneItem(x: 0.5, y: 100.5)
    bottom.marks = [
        SceneMark(type: .text, role: "axis-label", items: days.enumerated().map { label($0.element, 20 + Double($0.offset) * 40, 7, align: "center", baseline: "top", fill: theme.text) }),
        SceneMark(type: .rule, role: "axis-domain", items: [rule(0, 0, x2: 120, stroke: theme.axis)]),
    ]
    var bottomAxis = SceneMark(type: .group, role: "axis", items: [bottom])
    bottomAxis.orient = "bottom"
    var plot = SceneItem(x: 0, y: 0)
    plot.width = 120; plot.height = 100; plot.stroke = .color(theme.grid)
    plot.marks = [leftAxis, bottomAxis, SceneMark(type: .rect, role: "mark", name: "marks", items: bars)]
    var scene = Scene(width: 180, height: 150, originX: 40, originY: 10, root: SceneMark(type: .group, role: "frame", name: "root", items: [plot]),
                      summary: "bar, x = day, y = orders, 3 marks")
    scene.encoding = SceneEncoding(x: .init(field: "day", title: "day", isNumeric: false), y: .init(field: "orders", title: "orders", isNumeric: true))
    return scene
}

/// A line of four points, five symbols, a rect with a gradient and a group that clips.
func mixedScene() -> Scene {
    var points: [SceneItem] = []
    for (k, y) in [80.0, 20, 60, 40].enumerated() {
        var p = SceneItem(x: Double(k) * 50, y: y)
        p.stroke = .color("#e45756"); p.strokeWidth = 2; p.interpolate = "monotone"
        p.datum = ["t": .number(Double(k)), "v": .number(y)]
        points.append(p)
    }
    var lineGroupItem = SceneItem(x: 0, y: 0)
    lineGroupItem.width = 200; lineGroupItem.height = 100
    lineGroupItem.marks = [SceneMark(type: .line, role: "mark", name: "marks", items: points)]
    let symbols: [SceneItem] = ["circle", "square", "diamond", "cross", "triangle-up"].enumerated().map { k, shape in
        var s = SceneItem(x: 20 + Double(k) * 40, y: 130)
        s.size = 144; s.shape = shape; s.fill = .color("#54a24b")
        s.datum = ["shape": .string(shape)]
        return s
    }
    var gradient = SceneItem(x: 220, y: 0)
    gradient.width = 16; gradient.height = 100
    gradient.fill = .gradient(LinearGradient(x1: 0, y1: 1, x2: 0, y2: 0, stops: [.init(offset: 0, color: "#ffffff"), .init(offset: 1, color: "#0000ff")]))
    var clipped = SceneItem(x: 0, y: 160)
    clipped.width = 50; clipped.height = 20; clipped.clip = true
    var wide = SceneItem(x: -20, y: 0)
    wide.width = 200; wide.height = 20; wide.fill = .color("#f58518")
    clipped.marks = [SceneMark(type: .rect, role: "mark", name: "wide", items: [wide])]
    var plot = SceneItem(x: 0, y: 0)
    plot.width = 240; plot.height = 180
    var under = SceneMark(type: .rect, role: "mark", name: "under", items: { var r = SceneItem(x: 140, y: 150); r.width = 20; r.height = 20; r.fill = .color("#000000"); return [r] }())
    under.zindex = 0
    var over = SceneMark(type: .rect, role: "mark", name: "over", items: { var r = SceneItem(x: 140, y: 150); r.width = 20; r.height = 20; r.fill = .color("#ff00ff"); return [r] }())
    over.zindex = 1
    plot.marks = [
        over, under,
        SceneMark(type: .group, role: "scope", name: "pathgroup", items: [lineGroupItem]),
        SceneMark(type: .symbol, role: "mark", name: "symbols", items: symbols),
        SceneMark(type: .rect, role: "legend-gradient", items: [gradient]),
        SceneMark(type: .group, role: "scope", name: "clipper", items: [clipped]),
    ]
    return Scene(width: 260, height: 200, originX: 10, originY: 10, root: SceneMark(type: .group, role: "frame", name: "root", items: [plot]), summary: "mixed")
}

@MainActor
@Suite struct ChartViewsTests {
    @Test func aBarsPixelsAreItsColourAndTheRestIsTheBackground() throws {
        let image = try #require(ChartExport.image(barScene(), scale: 2, background: "white"))
        let p = Pixels(image, scale: 2)
        #expect(p.width == 360 && p.height == 300)
        // Tue: x 45...75 and y 10...100 of the plot, which begins at (40, 10).
        #expect(near(p.at(40 + 60, 10 + 50), 0x4c, 0x78, 0xa8))
        // Mon is 30 high: above it is background.
        #expect(near(p.at(40 + 20, 10 + 50), 255, 255, 255))
        #expect(near(p.at(40 + 20, 10 + 90), 0x4c, 0x78, 0xa8))
        // Between two bars.
        #expect(near(p.at(40 + 40, 10 + 95), 255, 255, 255))
        // The axis line at the left of the plot, and labels where the axes put them.
        #expect(p.hasInk(in: CGRect(x: 39.5, y: 40, width: 2, height: 2), otherThan: (255, 255, 255)))
        #expect(p.hasInk(in: CGRect(x: 40 + 10, y: 10 + 107, width: 22, height: 10), otherThan: (255, 255, 255)), "the label Mon")
        #expect(p.hasInk(in: CGRect(x: 2, y: 30, width: 14, height: 60), otherThan: (255, 255, 255)), "the title, turned")
        #expect(!p.hasInk(in: CGRect(x: 165, y: 20, width: 12, height: 60), otherThan: (255, 255, 255)), "nothing right of the plot")
        // Without a background the picture is transparent there.
        let clear = Pixels(try #require(ChartExport.image(barScene(), scale: 1)), scale: 1)
        #expect(clear.at(170, 50).a == 0)
    }

    @Test func linesSymbolsGradientsClipsAndOrderAreDrawn() throws {
        let p = Pixels(try #require(ChartExport.image(mixedScene(), scale: 2, background: "white")), scale: 2)
        // The line passes through its points (red) and, being monotone, not above the highest.
        #expect(near(p.at(10 + 50, 10 + 20), 0xe4, 0x57, 0x56, tolerance: 40))
        #expect(near(p.at(10 + 100, 10 + 60), 0xe4, 0x57, 0x56, tolerance: 40))
        #expect(!p.hasInk(in: CGRect(x: 10, y: 10, width: 200, height: 16), otherThan: (255, 255, 255)))
        // Every symbol is filled at its middle (the cross too: its arms meet there).
        for k in 0..<5 { #expect(near(p.at(10 + 20 + Double(k) * 40, 10 + 130), 0x54, 0xa2, 0x4b), "symbol \(k)") }
        // A square of size 144 is 12 wide: its corner is filled, the circle's is not.
        #expect(near(p.at(10 + 60 - 5, 10 + 130 - 5), 0x54, 0xa2, 0x4b))
        #expect(near(p.at(10 + 20 - 5.5, 10 + 130 - 5.5), 255, 255, 255))
        // The gradient runs from white at the bottom to blue at the top.
        let top = p.at(10 + 228, 10 + 3), bottom = p.at(10 + 228, 10 + 97)
        #expect(top.b > 240 && top.r < 30 && bottom.r > 225 && bottom.b > 240)
        // The clipping group shows 50 of the 200 wide rect, and nothing left of itself.
        #expect(near(p.at(10 + 40, 10 + 170), 0xf5, 0x85, 0x18))
        #expect(near(p.at(10 + 60, 10 + 170), 255, 255, 255))
        #expect(near(p.at(10 - 5, 10 + 170), 255, 255, 255))
        // The mark of the higher zindex is on top although it comes first.
        #expect(near(p.at(10 + 150, 10 + 160), 255, 0, 255))
    }

    @Test func textIsPlacedByItsAlignmentBaselineAndAngle() throws {
        func picture(_ item: SceneItem) throws -> Pixels {
            var plot = SceneItem(x: 0, y: 0)
            plot.width = 200; plot.height = 200
            plot.marks = [SceneMark(type: .text, role: "mark", items: [item])]
            let scene = Scene(width: 200, height: 200, originX: 0, originY: 0, root: SceneMark(type: .group, role: "frame", items: [plot]))
            return Pixels(try #require(ChartExport.image(scene, scale: 2, background: "white")), scale: 2)
        }
        let white = (255, 255, 255)
        // Left aligned, top baseline: to the right of and below the anchor.
        var p = try picture(label("HHHH", 100, 100, align: "left", baseline: "top", fill: "#000", size: 20))
        #expect(p.hasInk(in: CGRect(x: 100, y: 100, width: 40, height: 18), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 0, y: 0, width: 99, height: 200), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 0, y: 0, width: 200, height: 99), otherThan: white))
        // Right aligned, bottom baseline: to the left of and above it.
        p = try picture(label("HHHH", 100, 100, align: "right", baseline: "bottom", fill: "#000", size: 20))
        #expect(p.hasInk(in: CGRect(x: 60, y: 82, width: 40, height: 18), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 101, y: 0, width: 99, height: 200), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 0, y: 101, width: 200, height: 99), otherThan: white))
        // Turned by 270 degrees with its end at the anchor (an x axis' labels): it hangs below.
        p = try picture(label("HHHH", 100, 100, align: "right", baseline: "middle", fill: "#000", angle: 270, size: 20))
        #expect(p.hasInk(in: CGRect(x: 92, y: 102, width: 16, height: 40), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 0, y: 0, width: 200, height: 99), otherThan: white))
        #expect(!p.hasInk(in: CGRect(x: 112, y: 0, width: 88, height: 200), otherThan: white))
        // A limit cuts the text with an ellipsis; no opacity draws nothing.
        var long = label("a very long label indeed", 10, 100, align: "left", baseline: "middle", fill: "#000", size: 12)
        long.limit = 60
        p = try picture(long)
        #expect(!p.hasInk(in: CGRect(x: 75, y: 0, width: 125, height: 200), otherThan: white))
        long.opacity = 0
        p = try picture(long)
        #expect(!p.hasInk(in: CGRect(x: 0, y: 0, width: 200, height: 200), otherThan: white))
    }

    @Test func aDarkWindowsThemeHasLightTextAndTheMeasurerIsTheDrawingFont() throws {
        let dark = ChartTheme.system(for: try #require(NSAppearance(named: .darkAqua)))
        let light = ChartTheme.system(for: try #require(NSAppearance(named: .aqua)))
        let d = try #require(ChartColor(dark.text)), l = try #require(ChartColor(light.text))
        #expect(d.r > 200 && d.g > 200 && d.b > 200)
        #expect(l.r < 60 && l.g < 60 && l.b < 60)
        #expect(ChartColor(dark.axis) != nil && ChartColor(dark.grid) != nil && ChartColor(light.grid) != nil)
        #expect(dark.mark == "#4c78a8" && dark.background == nil)
        // Drawn on a dark background, the labels' pixels are light.
        let p = Pixels(try #require(ChartExport.image(barScene(theme: dark), scale: 2, background: "#1e1e1e")), scale: 2)
        var lightest = 0
        for y in stride(from: 117.0, to: 128, by: 0.5) { for x in stride(from: 50.0, to: 72, by: 0.5) { lightest = max(lightest, p.at(x, y).r) } }
        #expect(lightest > 170)
        let m = AppKitTextMeasurer()
        let font = NSFont.systemFont(ofSize: 11, weight: .bold)
        #expect(abs(m.width(of: "Sum of revenue", fontSize: 11, bold: true) - Double(("Sum of revenue" as NSString).size(withAttributes: [.font: font]).width)) < 0.5)
        #expect(m.width(of: "Sum of revenue", fontSize: 11, bold: true) > m.width(of: "Sum of revenue", fontSize: 11, bold: false))
        #expect(m.width(of: "", fontSize: 11, bold: false) == 0)
    }

    @Test func aSceneIsWrittenAsPNGPDFAndSVG() throws {
        let scene = barScene()
        let png = try #require(ChartExport.png(scene, scale: 2, background: "white"))
        // To look at what the tests draw: CHART_VIEWS_SHOTS=<folder> swift test --filter ChartViewsTests
        if let folder = ProcessInfo.processInfo.environment["CHART_VIEWS_SHOTS"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: folder + "/bars.png"))
            try ChartExport.png(mixedScene(), scale: 2, background: "white")?.write(to: URL(fileURLWithPath: folder + "/mixed.png"))
            let dark = ChartTheme.system(for: NSAppearance(named: .darkAqua)!)
            try ChartExport.png(barScene(theme: dark), scale: 2, background: "#1e1e1e")?.write(to: URL(fileURLWithPath: folder + "/bars-dark.png"))
        }
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))
        let rep = try #require(NSBitmapImageRep(data: png))
        #expect(rep.pixelsWide == 360 && rep.pixelsHigh == 300)
        let pdf = try #require(ChartExport.pdf(scene))
        #expect(pdf.prefix(4) == Data("%PDF".utf8) && pdf.count > 500)
        let document = try #require(CGPDFDocument(CGDataProvider(data: pdf as CFData)!))
        #expect(document.numberOfPages == 1)
        #expect(document.page(at: 1)?.getBoxRect(.mediaBox) == CGRect(x: 0, y: 0, width: 180, height: 150))

        let svg = SceneSVG().text(scene)
        #expect(svg.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\"") && svg.contains("width=\"180\" height=\"150\""))
        #expect(svg.contains("<g transform=\"translate(40,10)\">"))
        #expect(svg.contains("<rect x=\"45\" y=\"10\" width=\"30\" height=\"90\" fill=\"#4c78a8\"/>"))
        #expect(svg.contains("<line x1=\"0\" y1=\"100\" x2=\"0\" y2=\"0\" fill=\"none\" stroke=\"#888\" stroke-width=\"1\"/>"))
        #expect(svg.contains("text-anchor=\"middle\"") && svg.contains(">Tue</text>"))
        #expect(svg.contains("<text transform=\"translate(-30,50) rotate(-90) translate(0,-2)\" text-anchor=\"middle\" font-family=\"sans-serif\" font-size=\"11px\" font-weight=\"bold\" fill=\"#000\">orders</text>"))
        #expect(svg.components(separatedBy: "<g").count == svg.components(separatedBy: "</g>").count)
        let mixed = SceneSVG(background: "white").text(mixedScene())
        #expect(mixed.contains("<linearGradient id=\"gradient") && mixed.contains("fill=\"url(#gradient"))
        #expect(mixed.contains("<clipPath id=\"clip") && mixed.contains("clip-path=\"url(#clip"))
        #expect(mixed.contains("<path d=\"M0,80C") && mixed.contains("stroke=\"#e45756\" stroke-width=\"2\""))
        #expect(mixed.contains("<rect width=\"260\" height=\"200\" fill=\"white\"/>"))
        // NSImage reads it (as the reference pictures are made).
        #expect(NSImage(data: Data(mixed.utf8)) != nil)
        #expect(SceneSVG.pathData([.move(1, 2), .line(3.5, 4), .close]) == "M1,2L3.5,4Z")
    }

    @Test func whatIsUnderAPointIsFound() throws {
        let scene = barScene()
        let hits = SceneHitTester(scene: scene)
        #expect(hits.targets.count == 3)
        // Inside Tue's bar (picture coordinates: the plot begins at 40, 10).
        let tue = try #require(hits.nearest(toX: 100, y: 60))
        #expect(tue.datum?["day"] == .string("Tue") && tue.markName == "marks" && tue.markType == .rect)
        #expect(tue.bounds == Bounds(85, 20, 115, 110))
        #expect(tue.lines == ["day: Tue", "orders: 30"])
        // The path leads back to the item.
        let found = try #require(scene.item(at: tue.path))
        #expect(found.mark.name == "marks" && found.item.datum?["orders"] == .number(30))
        #expect(scene.item(at: [9, 9]) == nil && scene.item(at: [2]) == nil)
        // Just above Mon's short bar: still Mon. Far away: nothing.
        #expect(hits.nearest(toX: 60, y: 70)?.datum?["day"] == .string("Mon"))
        #expect(hits.nearest(toX: 60, y: 20) == nil)
        #expect(hits.nearest(toX: 175, y: 140, maxDistance: 5) == nil)
        // A rectangle over the first two bars; one beside all of them.
        #expect(hits.targets(in: Bounds(40, 90, 100, 100)).compactMap { $0.datum?["day"]?.text } == ["Mon", "Tue"])
        #expect(hits.targets(in: Bounds(0, 0, 30, 150)).isEmpty)

        let mixed = SceneHitTester(scene: mixedScene())
        // The nearest symbol by its middle.
        #expect(mixed.nearest(toX: 10 + 62, y: 10 + 140)?.datum?["shape"] == .string("square"))
        // The line's point nearest in x, also when another is nearer as the crow flies.
        let point = try #require(mixed.nearest(toX: 10 + 55, y: 10 + 30))
        #expect(point.markType == .line && point.datum?["t"] == .number(1))
        #expect(point.centerX == 60 && point.centerY == 30 && point.markPath == [2, 0, 0])
        // Of two rects over each other the smaller wins; here they are the same: one of them.
        #expect(mixed.nearest(toX: 10 + 150, y: 10 + 160)?.markType == .rect)
        // Axes, legends and what a group clips away are not data: the legend's gradient is no target.
        #expect(!mixed.targets.contains { $0.bounds.x1 > 225 })
        // Without a description the datum's fields are read out by name.
        #expect(point.lines == ["t: 1", "v: 20"])
    }

    @Test func theViewCompilesForItsSizeAndAgainWhenItChanges() throws {
        let view = ChartView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView?.addSubview(view)
        var asked: [(Double?, Double?)] = []
        view.compile = { options in
            asked.append((options.containerWidth, options.containerHeight))
            return .success(barScene(theme: options.theme))
        }
        view.layoutSubtreeIfNeeded()
        view.refresh()
        #expect(asked.count == 1 && asked[0].0 == 300 && asked[0].1 == 200)
        #expect(view.scene?.summary == "bar, x = day, y = orders, 3 marks")
        #expect(view.lastOptions?.measurer is AppKitTextMeasurer)
        #expect(view.intrinsicContentSize == NSSize(width: 180, height: 150))
        #expect(view.accessibilityLabel() == "bar, x = day, y = orders, 3 marks")
        // Nothing changed: no compile.
        view.refresh()
        view.display()
        #expect(asked.count == 1)
        // Three changes of size before the next layout are one compile, for the last size.
        view.setFrameSize(NSSize(width: 400, height: 220))
        view.setFrameSize(NSSize(width: 450, height: 240))
        view.setFrameSize(NSSize(width: 500, height: 260))
        view.layoutSubtreeIfNeeded()
        view.refresh()
        #expect(asked.count == 2 && asked[1].0 == 500 && asked[1].1 == 260)
        // Another appearance: again, with that appearance's colours.
        view.appearance = NSAppearance(named: .darkAqua)
        view.refresh()
        #expect(asked.count == 3)
        let options = try #require(view.lastOptions)
        let text = try #require(ChartColor(options.theme.text))
        #expect(text.r > 200)
        // It draws: the bar's colour where the bar is (the scene is centred across the view).
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let p = Pixels(try #require(rep.cgImage), scale: Double(rep.pixelsWide) / 500)
        #expect(view.sceneOrigin == NSPoint(x: 160, y: 0))
        #expect(near(p.at(160 + 100, 60), 0x4c, 0x78, 0xa8, tolerance: 12))
    }

    @Test func aFailureIsShownInWordsNotAsABlank() throws {
        struct Wrong: LocalizedError { var errorDescription: String? { "unknown mark 'bars'; marks are bar, line, area, point" } }
        let view = ChartView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        view.appearance = NSAppearance(named: .aqua)
        view.compile = { _ in .failure(Wrong()) }
        view.refresh()
        #expect(view.scene == nil)
        #expect(view.failure == "unknown mark 'bars'; marks are bar, line, area, point")
        #expect(view.accessibilityLabel() == view.failure)
        #expect(view.accessibilityChartDescriptor == nil)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let p = Pixels(try #require(rep.cgImage), scale: Double(rep.pixelsWide) / 300)
        var inked = 0
        for y in stride(from: 4.0, to: 40, by: 0.5) { for x in stride(from: 6.0, to: 290, by: 0.5) where p.at(x, y).a > 60 { inked += 1 } }
        #expect(inked > 200, "the message is drawn")
        // Compiling again with a closure that works shows the chart.
        view.compile = { _ in .success(barScene()) }
        view.refresh()
        #expect(view.scene != nil && view.failure == nil)
    }

    @Test func hoverMarksTheNearestItemAndReadsItOut() throws {
        let view = ChartView(frame: NSRect(x: 0, y: 0, width: 180, height: 150))
        view.compile = { _ in .success(barScene()) }
        view.refresh()
        #expect(view.hovered == nil && view.readoutLines.isEmpty)
        view.hover(at: NSPoint(x: 100, y: 60))
        #expect(view.hovered?.datum?["day"] == .string("Tue"))
        #expect(view.readoutLines == ["day: Tue", "orders: 30"])
        let readout = try #require(view.subviews.first { $0 is ChartReadoutView })
        #expect(!readout.isHidden && view.bounds.contains(readout.frame))
        // The highlight is drawn around the bar in the accent colour: the picture differs.
        func picture() throws -> Data {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            readout.isHidden = true
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.tiffRepresentation)
        }
        let marked = try picture()
        // Near the corner the readout stays inside the view.
        view.hover(at: NSPoint(x: 150, y: 105))
        #expect(view.hovered?.datum?["day"] == .string("Wed"))
        #expect(view.bounds.contains(readout.frame))
        // Away from everything: both gone.
        view.hover(at: NSPoint(x: 175, y: 145))
        #expect(view.hovered == nil && view.readoutLines.isEmpty && readout.isHidden)
        #expect(try picture() != marked)
        // What a click would get is the same question.
        #expect(view.target(at: NSPoint(x: 60, y: 100))?.datum?["day"] == .string("Mon"))
    }

    @Test func theChartDescribesItselfToVoiceOver() throws {
        let scene = barScene()
        let d = try #require(ChartView.chartDescriptor(for: scene))
        #expect(d.title == "bar, x = day, y = orders, 3 marks")
        let x = try #require(d.xAxis as? AXCategoricalDataAxisDescriptor)
        #expect(x.title == "day" && x.categoryOrder == ["Mon", "Tue", "Wed"])
        let y = try #require(d.yAxis)
        #expect(y.title == "orders" && y.range == 0...30)
        #expect(d.series.count == 1 && d.series[0].name == "orders" && !d.series[0].isContinuous)
        #expect(d.series[0].dataPoints.map { $0.yValue.map { $0.__number } } == [10, 30, 20])
        #expect(d.series[0].dataPoints.map { $0.xValue.__category } == ["Mon", "Tue", "Wed"])
        // A line over numbers: a numeric x axis and a continuous series.
        var line = mixedScene()
        line.encoding = SceneEncoding(x: .init(field: "t", title: "t", isNumeric: true), y: .init(field: "v", title: "value", isNumeric: true))
        let l = try #require(ChartView.chartDescriptor(for: line))
        let lx = try #require(l.xAxis as? AXNumericDataAxisDescriptor)
        #expect(lx.range == 0...3 && l.series.count == 1 && l.series[0].isContinuous && l.series[0].dataPoints.count == 4)
        // A scene that does not say which fields x and y are has no descriptor (its label remains).
        #expect(ChartView.chartDescriptor(for: mixedScene()) == nil)
        let view = ChartView(frame: NSRect(x: 0, y: 0, width: 180, height: 150))
        view.compile = { _ in .success(scene) }
        view.refresh()
        #expect(view.accessibilityChartDescriptor?.series.count == 1)
        #expect(view.isAccessibilityElement())
    }

    /// The box beside the pointer is laid out before it has a size (it is made with the chart, and sized when the
    /// pointer first rests on an item): its text then has no frame, not one at infinity. (Every start of the app
    /// logged "NSLayoutConstraint is being configured with a constant that exceeds internal limits" for it.)
    @MainActor @Test func theReadoutWithoutASizeGivesItsTextNoFrameAtInfinity() {
        for size in [NSSize.zero, NSSize(width: 5, height: 3), NSSize(width: 12, height: 8), NSSize(width: 120, height: 40)] {
            let readout = ChartReadoutView(frame: NSRect(origin: .zero, size: size))
            readout.lines = ["x: 1", "y: 2"]
            readout.layoutSubtreeIfNeeded()
            readout.layout()
            let frame = readout.subviews[0].frame
            #expect(frame.origin.x.isFinite && frame.origin.y.isFinite && frame.origin.x <= 6 && frame.origin.y <= 4 && frame.width >= 0 && frame.height >= 0, "\(size): \(frame)")
            if size.width > 12 { #expect(frame == NSRect(x: 6, y: 4, width: size.width - 12, height: size.height - 8)) }
        }
    }
}
