// The reference for the chart tests is JavaScript (Vega and Vega-Lite, run in JavaScriptCore).
// None of it may reach the app: no target but the reference tests imports JavaScriptCore or
// WebKit, no JavaScript bundle is in the repository's sources or resources, and the charts are
// not drawn with Swift Charts or SwiftUI. Checked from the files, so that it cannot be
// forgotten.
import Foundation
import Testing

@Test func nothingThatShipsRunsJavaScriptOrHoldsTheBundles() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func files(under folder: String) -> [URL] {
        guard let e = FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil) else { return [] }
        return e.compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
    }
    let sources = files(under: "Sources")
    #expect(sources.count > 100)
    for file in sources where ["swift", "c", "h", "m", "mm"].contains(file.pathExtension) {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") where line.hasPrefix("import ") || line.hasPrefix("@import ") || line.hasPrefix("#import ") || line.hasPrefix("@testable import ") {
            for banned in ["JavaScriptCore", "WebKit", "Charts", "SwiftUI"] {
                #expect(!line.split(whereSeparator: { " ;<>\"/".contains($0) }).contains(Substring(banned)), "\(file.path) has '\(line)'")
            }
        }
        #expect(!text.contains("JSContext") && !text.contains("WKWebView"), "\(file.path) uses a JavaScript engine or a web view")
    }
    // No JavaScript among what is compiled or copied into the bundle, and no file of the bundles' size or name anywhere in the repository.
    for file in sources + files(under: "Resources") + files(under: "ThirdParty") {
        #expect(!["js", "mjs", "cjs", "wasm", "html"].contains(file.pathExtension.lowercased()), "\(file.path) is JavaScript or HTML among the app's files")
    }
    for file in files(under: "Tests") + files(under: "scripts") {
        let name = file.lastPathComponent.lowercased()
        #expect(!name.contains("vega.min") && !name.contains("vega-lite.min") && name != "vega.js" && name != "vega-lite.js", "\(file.path): the reference bundles belong in build/vega-ref, not in the repository")
    }
    // Only the reference tests may import JavaScriptCore; the script that makes the pictures compiles the same file.
    let tests = files(under: "Tests").filter { $0.pathExtension == "swift" }
    for file in tests where !file.path.contains("/VegaLiteReferenceTests/") {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        #expect(!text.split(separator: "\n").contains { $0.hasPrefix("import JavaScriptCore") }, "\(file.path) imports JavaScriptCore")
    }
    // The package: the targets that make up the app do not depend on the reference tests' target, and nothing links the framework by hand.
    let package = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
    #expect(!package.contains("linkedFramework(\"JavaScriptCore\")") && !package.contains("linkedFramework(\"WebKit\")"))
    #expect(package.components(separatedBy: "VegaLiteReferenceTests").count == 3, "VegaLiteReferenceTests is named once as a target (and once in its path) and is nobody's dependency")
    // The script that puts the app together copies no JavaScript.
    let build = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
    #expect(!build.contains("vega-ref") && !build.contains(".min.js") && !build.contains("chart-tool"))
}
