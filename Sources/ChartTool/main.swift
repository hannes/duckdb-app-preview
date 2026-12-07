// chart-tool: a spec to a picture, from the command line. For working on the chart renderer
// and for the pictures in build/chart-shots; not part of the app.
//   chart-tool png  <spec.vl.json> <out.png> [--dark] [--estimated-text] [--width W] [--height H]
//   chart-tool svg  <spec.vl.json> <out.svg>
//   chart-tool pdf  <spec.vl.json> <out.pdf>
//   chart-tool info <spec.vl.json>            the summary, the size and the bounds of every mark
//   chart-tool time                           compile and draw timings
//   chart-tool svg2png <in.svg> <out.png>     an SVG (Vega's) drawn by the system, for comparison
import AppKit
import ChartViews
import Foundation
import VegaLite

let args = CommandLine.arguments
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
guard args.count >= 2 else { fail("usage: chart-tool png|svg|pdf|info|time|svg2png …") }

func option(_ name: String) -> Double? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return Double(args[i + 1])
}

func options(dark: Bool, estimated: Bool) -> ChartOptions {
    var o = ChartOptions()
    if !estimated { o.measurer = AppKitTextMeasurer(); o.labelSeparation = 10 }
    o.theme = ChartTheme.system(for: NSAppearance(named: dark ? .darkAqua : .aqua)!)
    o.containerWidth = option("--width")
    o.containerHeight = option("--height")
    return o
}

func compile(_ path: String, _ o: ChartOptions) -> Scene {
    do {
        return try Chart.compile(json: try String(contentsOfFile: path, encoding: .utf8), options: o)
    } catch {
        fail("\(path): \(error)")
    }
}

switch args[1] {
case "png":
    guard args.count >= 4 else { fail("usage: chart-tool png <spec> <out.png> [--dark] [--estimated-text]") }
    let dark = args.contains("--dark")
    let scene = compile(args[2], options(dark: dark, estimated: args.contains("--estimated-text")))
    guard let data = ChartExport.png(scene, scale: 2, background: dark ? "#1e1e1e" : "#ffffff") else { fail("no picture") }
    try data.write(to: URL(fileURLWithPath: args[3]))
case "svg":
    guard args.count >= 4 else { fail("usage: chart-tool svg <spec> <out.svg>") }
    let o = options(dark: false, estimated: args.contains("--estimated-text"))
    let scene = compile(args[2], o)
    try SceneSVG(geometry: SceneGeometry(measurer: o.measurer), background: "#ffffff").text(scene).write(toFile: args[3], atomically: true, encoding: .utf8)
case "pdf":
    guard args.count >= 4 else { fail("usage: chart-tool pdf <spec> <out.pdf>") }
    let scene = compile(args[2], options(dark: false, estimated: false))
    guard let data = ChartExport.pdf(scene) else { fail("no PDF") }
    try data.write(to: URL(fileURLWithPath: args[3]))
case "info":
    guard args.count >= 3 else { fail("usage: chart-tool info <spec>") }
    var o = ChartOptions()
    o.containerWidth = option("--width")
    o.containerHeight = option("--height")
    let scene = compile(args[2], o)
    print(scene.summary)
    for note in scene.notes { print("note: \(note)") }
    print("picture \(scene.width) x \(scene.height), plot at \(scene.originX), \(scene.originY), \(scene.plotSize.width) x \(scene.plotSize.height)")
    let geometry = SceneGeometry()
    func walk(_ mark: SceneMark, _ depth: Int) {
        let b = geometry.bounds(of: mark)
        let pad = String(repeating: "  ", count: depth)
        print("\(pad)\(mark.type.rawValue)[\(mark.role)] \(mark.items.count) items, bounds \(b.x1) \(b.y1) \(b.x2) \(b.y2)")
        if mark.type == .group { for item in mark.items { for m in item.marks { walk(m, depth + 1) } } }
    }
    walk(scene.root, 0)
case "svg2png":
    guard args.count >= 4, let image = NSImage(contentsOfFile: args[2]) else { fail("usage: chart-tool svg2png <in.svg> <out.png>") }
    let w = Int(image.size.width * 2), h = Int(image.size.height * 2)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
    NSGraphicsContext.current = nil
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[3]))
case "time":
    func rnd(_ seed: UInt64) -> () -> Double {
        var s = seed
        return { s = (s &* 1664525 &+ 1013904223) % 4294967296; return Double(s) / 4294967296 }
    }
    func scatter(_ n: Int) -> DataTable {
        let r = rnd(7)
        let rows: [DataRow] = (0..<n).map { i in ["x": .number(r() * 100), "y": .number(r() * 50 + Double(i % 3) * 20), "g": .string(["a", "b", "c"][i % 3])] }
        return DataTable(columns: [.init(name: "x", kind: .number), .init(name: "y", kind: .number), .init(name: "g", kind: .text)], rows: rows)
    }
    let bars = DataTable(columns: [.init(name: "month", kind: .text), .init(name: "revenue", kind: .number)],
                         rows: ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].enumerated().map { ["month": .string($0.element), "revenue": .number(Double(100 + $0.offset * 7))] })
    let scatterSpec = try VegaLiteSpec(json: #"{"mark": "point", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}, "color": {"field": "g", "type": "nominal"}}}"#)
    let barSpec = try VegaLiteSpec(json: #"{"mark": "bar", "encoding": {"x": {"field": "month", "type": "nominal", "sort": null}, "y": {"field": "revenue", "type": "quantitative"}}}"#)
    let o = options(dark: false, estimated: false)
    func measure(_ name: String, _ spec: VegaLiteSpec, _ table: DataTable) throws {
        var compileTimes: [Double] = [], drawTimes: [Double] = []
        for _ in 0..<7 {
            let a = Date()
            let scene = try Chart.compile(spec: spec, data: table, options: o)
            let b = Date()
            _ = ChartExport.image(scene, scale: 2, background: "#ffffff")
            let c = Date()
            compileTimes.append(b.timeIntervalSince(a) * 1000)
            drawTimes.append(c.timeIntervalSince(b) * 1000)
        }
        compileTimes.sort(); drawTimes.sort()
        print(String(format: "%@: compile %.1f ms, draw %.1f ms (median of 7)", name, compileTimes[3], drawTimes[3]))
    }
    try measure("12 bars", barSpec, bars)
    try measure("1,000 points", scatterSpec, scatter(1000))
    try measure("5,000 points", scatterSpec, scatter(5000))
default:
    fail("unknown command \(args[1])")
}
