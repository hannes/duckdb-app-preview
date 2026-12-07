// The reference for the chart tests: the real Vega-Lite and Vega, run in the system's
// JavaScriptCore without a document. For tests and for scripts/chart-reference.sh only; nothing
// the app ships may import this file or JavaScriptCore (Tests/VegaLiteTests/ShippedTargetsTests.swift
// checks that). The two bundles are not in the repository: scripts/fetch-vega-reference.sh puts
// them into build/vega-ref.
#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

public final class VegaReference {
    public struct Output {
        public var vegaSpec: String
        public var scene: String
        public var svg: String
        /// {"origin": [left, top], "width": plot width, "height": plot height, "viewWidth": …, "viewHeight": …} (without the padding of 5).
        public var meta: String
    }
    public struct Failure: Error, CustomStringConvertible { public var description: String }

    let context: JSContext
    var lastException: String?

    /// `measure`: the width of a text for a font size and weight ("bold" or "normal"); `nil` leaves
    /// Vega's own estimate (0.8 × characters × size, cut to a whole number), which is what
    /// `EstimatedTextMeasurer` in VegaLite does as well.
    public init(vegaPath: String, vegaLitePath: String, measure: ((String, Double, String) -> Double)? = nil) throws {
        context = JSContext()!
        context.exceptionHandler = { [weak self] _, e in
            self?.lastException = (e?.toString() ?? "?") + " " + (e?.objectForKeyedSubscript("stack")?.toString() ?? "")
        }
        context.evaluateScript("""
        var console = {log(){}, warn(){}, error(){}, info(){}, debug(){}};
        if (typeof setTimeout === 'undefined') { globalThis.setTimeout = (f) => { Promise.resolve().then(f); return 0; }; globalThis.clearTimeout = () => {}; }
        if (typeof structuredClone === 'undefined') globalThis.structuredClone = (v) => JSON.parse(JSON.stringify(v));
        """)
        context.evaluateScript(try String(contentsOfFile: vegaPath, encoding: .utf8), withSourceURL: URL(string: "vega.js"))
        context.evaluateScript(try String(contentsOfFile: vegaLitePath, encoding: .utf8), withSourceURL: URL(string: "vega-lite.js"))
        if let e = lastException { throw Failure(description: "loading: " + e) }
        if let measure {
            let block: @convention(block) (String, Double, String) -> Double = { measure($0, $1, $2) }
            context.setObject(block, forKeyedSubscript: "nativeMeasure" as NSString)
            context.evaluateScript("vega.textMetrics.width = (item, text) => nativeMeasure(String(text == null ? item.text : text), item.fontSize || 11, String(item.fontWeight || 'normal'));")
        }
        context.evaluateScript("""
        var __out = null;
        function __render(specText) {
          __out = null;
          const vg = vegaLite.compile(JSON.parse(specText)).spec;
          const view = new vega.View(vega.parse(vg), {renderer: 'none'});
          return view.runAsync().then(() => view.toSVG()).then(svg => {
            __out = {vg: JSON.stringify(vg, null, 1), scene: vega.sceneToJSON(view.scenegraph().root, 1), svg: svg,
                     meta: JSON.stringify({origin: view.origin(), width: view.width(), height: view.height(), viewWidth: view._viewWidth, viewHeight: view._viewHeight})};
            view.finalize();
          });
        }
        """)
    }

    public var versions: String {
        context.evaluateScript("'vega ' + vega.version + ', vega-lite ' + vegaLite.version")!.toString()
    }

    public func render(spec: String) throws -> Output {
        lastException = nil
        context.setObject(spec, forKeyedSubscript: "__spec" as NSString)
        context.evaluateScript("var __err = null; try { __render(__spec).catch(e => { __err = String(e) + ' ' + e.stack; }); } catch (e) { __err = String(e) + ' ' + e.stack; }")
        let out = context.evaluateScript("__out")!
        if out.isNull || out.isUndefined {
            throw Failure(description: context.evaluateScript("__err")?.toString() ?? lastException ?? "no result")
        }
        return Output(vegaSpec: out.objectForKeyedSubscript("vg").toString(), scene: out.objectForKeyedSubscript("scene").toString(),
                      svg: out.objectForKeyedSubscript("svg").toString(), meta: out.objectForKeyedSubscript("meta").toString())
    }
}
#endif
