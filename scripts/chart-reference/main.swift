// Writes what the real Vega-Lite and Vega make of every spec of the corpus: the compiled Vega
// spec, the scenegraph as JSON and the SVG. Built and run by scripts/chart-reference.sh, together
// with Tests/VegaLiteReferenceTests/ReferenceRunner.swift. A development tool: not a target of the package.
import AppKit
import Foundation

let args = CommandLine.arguments
guard args.count >= 5 else { print("usage: refdump vega.min.js vega-lite.min.js <corpus dir or spec file> <out dir> [--native-text]"); exit(2) }
let native = args.contains("--native-text")
let measure: ((String, Double, String) -> Double)? = native ? { text, size, weight in
    let font = NSFont.systemFont(ofSize: size, weight: weight == "bold" ? .bold : .regular)
    return (text as NSString).size(withAttributes: [.font: font]).width
} : nil
let reference = try VegaReference(vegaPath: args[1], vegaLitePath: args[2], measure: measure)
print(reference.versions)
var isDir: ObjCBool = false
FileManager.default.fileExists(atPath: args[3], isDirectory: &isDir)
let files = isDir.boolValue
    ? try FileManager.default.contentsOfDirectory(atPath: args[3]).filter { $0.hasSuffix(".vl.json") }.sorted().map { args[3] + "/" + $0 }
    : [args[3]]
try FileManager.default.createDirectory(atPath: args[4], withIntermediateDirectories: true)
for file in files {
    let name = (file as NSString).lastPathComponent.replacingOccurrences(of: ".vl.json", with: "")
    do {
        let out = try reference.render(spec: try String(contentsOfFile: file, encoding: .utf8))
        let base = args[4] + "/" + name + (native ? ".native" : "")
        try out.vegaSpec.write(toFile: base + ".vg.json", atomically: true, encoding: .utf8)
        try out.scene.write(toFile: base + ".scene.json", atomically: true, encoding: .utf8)
        try out.svg.write(toFile: base + ".svg", atomically: true, encoding: .utf8)
        try out.meta.write(toFile: base + ".meta.json", atomically: true, encoding: .utf8)
        print("ok  ", name)
    } catch {
        print("FAIL", name, error)
    }
}
