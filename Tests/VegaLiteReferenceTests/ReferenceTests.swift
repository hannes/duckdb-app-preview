// Every spec of the corpus (Corpus/*.vl.json) compiled by us and by the real Vega-Lite and
// Vega, with the same estimate of text widths on both sides, and the two scenes compared.
// The reference runs in the system's JavaScriptCore from the bundles in build/vega-ref
// (scripts/fetch-vega-reference.sh); without them, and on Linux, the test does nothing.
// CHART_REFERENCE_REPORT=<file> writes what differs for every spec.
import Foundation
import Testing
import VegaLite

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The specs that are known to differ from Vega, and why. Everything else has to match.
let knownDifferences: [String: String] = [:]

#if canImport(JavaScriptCore)
@Test func theCorpusIsDrawnAsVegaDrawsIt() throws {
    let vega = packageRoot.appendingPathComponent("build/vega-ref/vega.min.js").path
    let vegaLite = packageRoot.appendingPathComponent("build/vega-ref/vega-lite.min.js").path
    guard FileManager.default.fileExists(atPath: vega), FileManager.default.fileExists(atPath: vegaLite) else {
        print("VegaLiteReferenceTests: no reference bundles in build/vega-ref (scripts/fetch-vega-reference.sh fetches them); nothing compared")
        return
    }
    let reference = try VegaReference(vegaPath: vega, vegaLitePath: vegaLite)
    let corpus = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Corpus")
    let files = try FileManager.default.contentsOfDirectory(atPath: corpus.path).filter { $0.hasSuffix(".vl.json") }.sorted()
    #expect(files.count >= 30)
    var report = "\(reference.versions)\n"
    var matched = 0
    for file in files {
        let name = file.replacingOccurrences(of: ".vl.json", with: "")
        let text = try String(contentsOf: corpus.appendingPathComponent(file), encoding: .utf8)
        var differences: [String] = []
        do {
            let out = try reference.render(spec: text)
            let scene = try Chart.compile(json: text)
            let ours = SceneFlattener.flatten(scene: scene)
            let theirs = SceneFlattener.flatten(vega: try JSONValue(parsing: out.scene))
            differences = SceneFlattener.compare(ours: ours, vega: theirs)
            let meta = try JSONValue(parsing: out.meta)
            let origin = meta["origin"]?.array?.compactMap(\.number) ?? [0, 0]
            let plot = scene.plotSize
            // Vega's view size is without the padding of 5 around it; ours is with.
            let checks: [(String, Double, Double)] = [
                ("plot width", plot.width, meta["width"]?.number ?? -1), ("plot height", plot.height, meta["height"]?.number ?? -1),
                ("left", scene.originX - 5, origin[0]), ("top", scene.originY - 5, origin[1]),
                ("picture width", scene.width - 10, meta["viewWidth"]?.number ?? -1), ("picture height", scene.height - 10, meta["viewHeight"]?.number ?? -1),
            ]
            for (what, a, b) in checks where abs(a - b) > 0.05 { differences.append("\(what): \(a), Vega's is \(b)") }
        } catch {
            differences = ["failed: \(error)"]
        }
        if differences.isEmpty { matched += 1; report += "ok    \(name)\n" } else {
            report += "DIFF  \(name)\n" + differences.prefix(14).map { "        \($0)\n" }.joined()
            if differences.count > 14 { report += "        (\(differences.count - 14) more)\n" }
        }
        if knownDifferences[name] == nil {
            #expect(differences.isEmpty, "\(name) differs from Vega: \(differences.prefix(5).joined(separator: "; "))")
        }
    }
    report += "\(matched) of \(files.count) specs match Vega\n"
    print("VegaLiteReferenceTests: \(matched) of \(files.count) specs match Vega")
    if let path = ProcessInfo.processInfo.environment["CHART_REFERENCE_REPORT"] {
        try report.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
#endif

/// The comparison itself: a scene against itself is the same, and a moved bar, a changed
/// label, a missing item and another colour are each found.
@Test func theComparisonFindsWhatDiffers() throws {
    let spec = #"{"data": {"values": [{"k": "a", "v": 3}, {"k": "b", "v": 5}]}, "mark": "bar", "encoding": {"x": {"field": "k", "type": "nominal"}, "y": {"field": "v", "type": "quantitative"}, "color": {"field": "k", "type": "nominal"}}}"#
    let scene = try Chart.compile(json: spec)
    let flat = SceneFlattener.flatten(scene: scene)
    #expect(SceneFlattener.compare(ours: flat, vega: flat).isEmpty)
    #expect(flat.contains { $0.path == "mark#0" && $0.type == "rect" && $0.items.count == 2 })
    #expect(flat.contains { $0.path.hasSuffix("axis-label#0") })
    #expect(flat.contains { $0.path.contains("legend#0") && $0.type == "symbol" })

    func changed(_ change: (inout SceneItem) -> Void, in role: String) -> [String] {
        var other = scene
        func visit(_ mark: inout SceneMark) -> Bool {
            if mark.role == role, mark.type != .group, !mark.items.isEmpty { change(&mark.items[0]); return true }
            for i in mark.items.indices { for m in mark.items[i].marks.indices { if visit(&mark.items[i].marks[m]) { return true } } }
            return false
        }
        #expect(visit(&other.root))
        return SceneFlattener.compare(ours: SceneFlattener.flatten(scene: other), vega: flat)
    }
    #expect(changed({ $0.x += 1 }, in: "mark").count == 1)
    #expect(changed({ $0.height = ($0.height ?? 0) + 0.2 }, in: "mark").count == 1)
    #expect(changed({ $0.fill = .color("#000001") }, in: "mark").count == 1)
    #expect(changed({ $0.text = "other" }, in: "axis-label").count == 1)
    #expect(changed({ $0.opacity = 0 }, in: "axis-label").count == 1)
    #expect(changed({ $0.y += 0.5 }, in: "axis-tick").count == 1)
    #expect(changed({ $0.fill = .color("red") }, in: "legend-symbol").count == 1)
    #expect(changed({ $0.x -= 3 }, in: "axis-title").count == 1)
    var fewer = scene
    fewer.root.items[0].marks.removeAll { $0.role == "legend" }
    #expect(!SceneFlattener.compare(ours: SceneFlattener.flatten(scene: fewer), vega: flat).isEmpty)
}
