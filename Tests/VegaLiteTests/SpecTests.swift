// Reading a spec: what is supported is read, everything else is an error that says where,
// what, and what can be written instead. A small local model writes these specs, so the
// messages are part of the contract.
import Foundation
import Testing
@testable import VegaLite

func issues(_ json: String) -> [String] {
    do { _ = try VegaLiteSpec(json: json); return [] } catch let e as SpecError { return e.issues.map { $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)" } } catch { return ["\(error)"] }
}

let sales = DataTable(columns: [.init(name: "region", kind: .text), .init(name: "revenue", kind: .number), .init(name: "day", kind: .date), .init(name: "product", kind: .text)],
                      cells: [["North", "12", "2024-01-01", "Tea"], ["South", "30", "2024-01-02", "Tea"], ["North", "7.5", "2024-02-01", "Coffee"], ["East", nil, "2024-02-03", "Coffee"]],
                      timeZone: pacific.timeZone)

func compileIssues(_ json: String, _ table: DataTable? = sales) -> [String] {
    do { _ = try Chart.compile(json: json, data: table); return [] } catch ChartError.spec(let e) { return e.issues.map { $0.path.isEmpty ? $0.message : "\($0.path): \($0.message)" } } catch { return ["\(error)"] }
}

@Test func aSpecOfTheSubsetIsRead() throws {
    let spec = try VegaLiteSpec(json: """
    {"$schema": "https://vega.github.io/schema/vega-lite/v6.json", "title": "Revenue", "width": "container", "height": 200,
     "data": {"values": [{"region": "North", "revenue": 12}, {"region": "South", "revenue": 30}]},
     "mark": {"type": "bar", "color": "steelblue", "cornerRadius": 2},
     "encoding": {"x": {"field": "region", "type": "nominal", "sort": "-y", "axis": {"labelAngle": 0, "title": null}},
                  "y": {"field": "revenue", "type": "quantitative", "aggregate": "sum", "stack": "normalize", "scale": {"zero": true, "nice": false}},
                  "color": {"field": "region", "type": "nominal", "legend": null, "scale": {"scheme": "set2"}},
                  "tooltip": [{"field": "region"}, {"field": "revenue", "aggregate": "mean"}]},
     "config": {"view": {"stroke": null}}}
    """)
    #expect(spec.title == "Revenue")
    #expect(spec.width == .container && spec.height == .points(200))
    #expect(spec.layers.count == 1)
    let view = spec.layers[0]
    #expect(view.mark.kind == .bar && view.mark.color == "steelblue" && view.mark.cornerRadius == 2)
    #expect(view.def(.x)?.sort == .channel(.y, descending: true))
    #expect(view.def(.x)?.axis?.labelAngle == 0 && view.def(.x)?.axis?.title == .some(nil))
    #expect(view.def(.y)?.aggregate == .sum && view.def(.y)?.stack == .normalize && view.def(.y)?.scale?.nice == false)
    #expect(view.def(.color)?.legend?.hidden == true && view.def(.color)?.scale?.scheme == "set2")
    #expect(view.encoding[.tooltip]?.count == 2)
    #expect(spec.notes == ["config is not used: the chart is drawn in the app's own style"])
    if case .values(let rows, let columns) = spec.data { #expect(rows.count == 2 && columns == ["region", "revenue"]) } else { Issue.record("no inline values") }
    // "average" is mean; a layer takes the encoding beside the layer list.
    let layered = try VegaLiteSpec(json: #"{"data": {"name": "r3"}, "encoding": {"x": {"field": "a", "type": "temporal"}, "y": {"field": "b", "aggregate": "average"}}, "layer": [{"mark": "line"}, {"mark": {"type": "point", "filled": true}}]}"#)
    #expect(layered.layers.count == 2 && layered.layers[1].def(.y)?.aggregate == .mean && layered.data == .named("r3"))
}

@Test func whatIsWrongIsSaidSoThatItCanBeRepaired() {
    #expect(issues(#"{"mark": "bars", "encoding": {"x": {"field": "a"}}}"#)
            == ["mark: unknown mark 'bars' (did you mean 'bar'?); marks are bar, line, area, point, circle, square, rect, rule, tick, text"])
    #expect(issues(#"{"mark": "arc", "encoding": {"theta": {"field": "a"}}}"#)
            == ["mark: pie and donut charts (arc) are not supported yet; a bar chart shows the same shares; marks are bar, line, area, point, circle, square, rect, rule, tick, text"])
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "type": "category"}}}"#)
            == ["encoding.x.type: unknown type 'category'; types are quantitative, temporal, nominal, ordinal"])
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "type": "Q"}}}"#) == ["encoding.x.type: write the type in full: 'quantitative'"])
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "aggregate": "total"}}}"#)
            == ["encoding.x.aggregate: unknown aggregate 'total'; aggregates are count, sum, mean, median, min, max"])
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "timeUnit": "yearmonht"}}}"#).first?
            .hasPrefix("encoding.x.timeUnit: unknown time unit 'yearmonht' (did you mean 'yearmonth'?); time units are year, quarter, month") == true)
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a"}, "colour": {"field": "b"}}}"#).first?
            .hasPrefix("encoding.colour: unknown channel 'colour' (did you mean 'color'?); channels are x, y, x2, y2, color") == true)
    #expect(issues(#"{"mark": "line", "encoding": {"x": {"field": "a"}}}"#) == ["encoding: a line needs both x and y"])
    #expect(issues(#"{"encoding": {"x": {"field": "a"}}}"#).first?.hasPrefix("the spec has no mark; add \"mark\"") == true)
    #expect(issues("{\"mark\": \"bar\",") == ["the spec is not valid JSON: the JSON ends where a value should be (at character 15)"]
            || issues("{\"mark\": \"bar\",").first?.hasPrefix("the spec is not valid JSON") == true)
    // Several problems come together, in the order they are written.
    let many = issues(#"{"mark": "bar", "transform": [{"filter": "datum.a > 1"}], "encoding": {"x": {"field": "a", "type": "nominal", "axis": {"labelColor": "red"}}, "row": {"field": "b"}}}"#)
    #expect(many.count == 3)
    #expect(many[0] == "transform: transforms are not supported yet; use aggregate, bin and timeUnit inside the encoding, or compute the rows in SQL first")
    #expect(many[1].hasPrefix("encoding.x.axis.labelColor: unknown axis property 'labelColor'"))
    #expect(many[2] == "encoding.row: facets (row) are not supported yet; use color to tell groups apart")
}

@Test func everythingOutsideTheSubsetIsRefusedByName() {
    for (member, text) in [("facet", "{\"field\": \"a\"}"), ("repeat", "[\"a\"]"), ("concat", "[]"), ("hconcat", "[]"), ("vconcat", "[]"), ("params", "[]"),
                           ("selection", "{}"), ("projection", "{}"), ("resolve", "{}"), ("transform", "[]"), ("datasets", "{}"), ("autosize", "\"fit\"")] {
        let found = issues("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}}, \"\(member)\": \(text)}")
        #expect(found.count == 1 && found[0].hasPrefix("\(member): "), "\(member): \(found)")
    }
    for mark in ["arc", "boxplot", "errorbar", "errorband", "geoshape", "image", "trail"] {
        #expect(issues("{\"mark\": \"\(mark)\", \"encoding\": {\"x\": {\"field\": \"a\"}}}").first?.contains("not supported") == true, "\(mark)")
    }
    for channel in ["row", "column", "facet", "theta", "xOffset", "fill", "stroke", "href", "latitude"] {
        let found = issues("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"\(channel)\": {\"field\": \"b\"}}}")
        #expect(found.count == 1 && found[0].hasPrefix("encoding.\(channel): "), "\(channel): \(found)")
    }
    // Unknown names anywhere are errors, never ignored.
    #expect(issues(#"{"mark": {"type": "bar", "glow": 3}, "encoding": {"x": {"field": "a"}}}"#).first?.hasPrefix("mark.glow: unknown mark property 'glow'") == true)
    #expect(issues(#"{"mark": "bar", "wdith": 300, "encoding": {"x": {"field": "a"}}}"#).first?.hasPrefix("wdith: unknown member 'wdith' (did you mean 'width'?)") == true)
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "scale": {"clamp": true}}}}"#).first?.hasPrefix("encoding.x.scale.clamp: unknown scale property 'clamp'") == true)
    #expect(issues(#"{"mark": "bar", "encoding": {"x": {"field": "a", "legend": {"orient": "left"}}}}"#) == ["encoding.x.legend: only color, size, shape and opacity have a legend"])
    #expect(issues(#"{"mark": {"type": "line", "point": true}, "encoding": {"x": {"field": "a"}, "y": {"field": "b"}}}"#).first?.hasPrefix("mark.point: points on a line are drawn as a layer") == true)
}

@Test func aSpecCannotNameAFileOrAnAddress() {
    #expect(issues(#"{"data": {"url": "https://example.com/data.csv"}, "mark": "bar", "encoding": {"x": {"field": "a"}}}"#)
            == ["data.url: a chart cannot read a file or an address; put the rows in data.values, or name a result with data.name"])
    #expect(issues(#"{"data": {"url": "/etc/passwd", "format": {"type": "csv"}}, "mark": "bar", "encoding": {"x": {"field": "a"}}}"#).count == 2)
    #expect(issues(#"{"layer": [{"data": {"url": "x.json"}, "mark": "bar", "encoding": {"x": {"field": "a"}}}]}"#)
            == ["layer[0].data: a layer with data of its own is not supported yet; all layers draw the spec's data"])
    // Nothing under Sources/VegaLite opens a file or a connection at all.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/VegaLite")
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    #expect(files.count > 15)
    for file in files {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        for word in ["contentsOfFile", "String(contentsOf", "Data(contentsOf", "FileManager", "FileHandle", "URLSession", "fopen(", "Process(", "InputStream", "import AppKit", "import CoreGraphics", "JavaScriptCore"] {
            #expect(!text.contains(word), "\(file.lastPathComponent) uses \(word)")
        }
    }
}

@Test func fieldsAndTypesAreCheckedAgainstTheColumns() {
    #expect(compileIssues(#"{"mark": "bar", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "reveneu", "type": "quantitative"}}}"#)
            == ["encoding.y.field: field 'reveneu' is not a column (did you mean 'revenue'?); columns are region, revenue, day, product"])
    #expect(compileIssues(#"{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "product", "aggregate": "sum"}}}"#)
            == ["encoding.y: aggregate 'sum' needs numbers, and the column 'product' holds text; use the type nominal, or count the rows with {\"aggregate\": \"count\"}"])
    #expect(compileIssues(#"{"mark": "point", "encoding": {"x": {"field": "day", "type": "quantitative"}, "y": {"field": "revenue"}}}"#)
            == ["encoding.x: the type quantitative needs numbers, and the column 'day' holds dates; use the type temporal (and a timeUnit to group)"])
    #expect(compileIssues(#"{"mark": "point", "encoding": {"x": {"field": "revenue"}, "y": {"field": "revenue"}, "size": {"field": "region"}}}"#)
            == ["encoding.size.type: size shows numbers: its type is quantitative; use color to tell categories apart"])
    // The types need not be written: they follow from the columns.
    #expect(compileIssues(#"{"mark": "line", "encoding": {"x": {"field": "day"}, "y": {"field": "revenue"}, "color": {"field": "product"}}}"#) == [])
    #expect(compileIssues(#"{"layer": [{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "revenue"}}}, {"mark": "rule", "encoding": {"y": {"field": "nope"}}}]}"#)
            == ["layer[1].encoding.y.field: field 'nope' is not a column; columns are region, revenue, day, product"])
}

@Test func jsonIsReadInOrderAndWrittenBack() throws {
    let value = try JSONValue(parsing: #"{"b": [1, 2.5, -3e2, true, null, "x\"yé\n"], "a": {"z": {}, "y": []}}"#)
    #expect(value.members?.map(\.key) == ["b", "a"])
    #expect(value["b"]?.array?.count == 6 && value["b"]?.array?[2] == .number(-300))
    #expect(value["b"]?.array?[5] == .string("x\"y\u{e9}\n"))
    #expect(value.text() == #"{"b":[1,2.5,-300,true,null,"x\"yé\n"],"a":{"z":{},"y":[]}}"#)
    #expect(try JSONValue(parsing: value.text(pretty: true)) == value)
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: "{\"a\": 1,}") }
    #expect(throws: JSONValue.ParseError.self) { try JSONValue(parsing: "[1] 2") }
}
