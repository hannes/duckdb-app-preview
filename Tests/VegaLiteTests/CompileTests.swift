// The compile step where the reference comparison does not look: the transforms' numbers, a
// size of "container", the cap on rows, notes, the one-line summary, and the chooser.
import Foundation
import Testing
@testable import VegaLite

func rows(_ list: [[String: Double]]) -> [DataRow] { list.map { $0.mapValues(DataValue.number) } }

func marks(_ scene: Scene, named name: String = "marks") -> [SceneItem] {
    func find(_ mark: SceneMark) -> SceneMark? {
        if mark.name == name, mark.type != .group { return mark }
        for item in mark.items { for m in item.marks { if let hit = find(m) { return hit } } }
        return nil
    }
    return find(scene.root)?.items ?? []
}

func texts(_ scene: Scene, role: String) -> [String] {
    var out: [String] = []
    func visit(_ mark: SceneMark) {
        if mark.role == role { out += mark.items.filter { $0.opacity != 0 }.compactMap(\.text) }
        for item in mark.items { item.marks.forEach(visit) }
    }
    visit(scene.root)
    return out
}

@Test func stackingOffsetsAreVegas() {
    // zero: positive values go up from 0 and negative ones down, each group for itself, in the order asked for.
    var data: [DataRow] = [["g": .string("a"), "k": .string("x"), "v": .number(3)], ["g": .string("a"), "k": .string("y"), "v": .number(5)], ["g": .string("a"), "k": .string("z"), "v": .number(-2)],
                           ["g": .string("b"), "k": .string("x"), "v": .number(4)], ["g": .string("b"), "k": .string("y"), "v": .null]]
    var plan = TransformPlan.Stack(groupby: ["g"], field: "v", sortFields: [], sortDescending: [], normalize: false, start: "v0", end: "v1")
    InMemoryTransformer.stack(&data, plan)
    #expect(data.map { [$0["v0"]!.number!, $0["v1"]!.number!] } == [[0, 3], [3, 8], [0, -2], [0, 4], [4, 4]])
    // Sorted by k descending, as Vega-Lite orders the pieces of a stacked bar.
    plan.sortFields = ["k"]; plan.sortDescending = [true]
    InMemoryTransformer.stack(&data, plan)
    #expect(data.map { [$0["v0"]!.number!, $0["v1"]!.number!] } == [[5, 8], [0, 5], [0, -2], [0, 4], [0, 0]])
    // normalize: shares of the group's sum of magnitudes, running from 0 to 1.
    plan.normalize = true
    plan.sortFields = []; plan.sortDescending = []
    InMemoryTransformer.stack(&data, plan)
    #expect(close(data.prefix(3).flatMap { [$0["v0"]!.number!, $0["v1"]!.number!] }, [0, 0.3, 0.3, 0.8, 0.8, 1]))
    #expect(data[3]["v1"] == .number(1) && data[4]["v0"] == .number(1))
}

@Test func aggregatesBinsAndTimeUnitsAreComputedOverTheRows() throws {
    let t = InMemoryTransformer()
    var plan = TransformPlan()
    plan.aggregate = .init(groupby: ["g"], measures: [.init(op: .count, field: "", name: "__count"), .init(op: .sum, field: "v", name: "sum_v"), .init(op: .mean, field: "v", name: "mean_v"),
                                                      .init(op: .median, field: "v", name: "median_v"), .init(op: .min, field: "v", name: "min_v"), .init(op: .max, field: "v", name: "max_v")])
    let data: [DataRow] = [["g": .string("b"), "v": .number(4)], ["g": .string("a"), "v": .number(1)], ["g": .string("b"), "v": .null], ["g": .string("b"), "v": .number(10)],
                           ["g": .string("a"), "v": .string("7")], ["g": .string("b"), "v": .number(1)]]
    let out = try t.transform(data, plan: plan, timeZone: pacific.timeZone).rows
    // Groups in the order they first occur; a null is counted as a row and left out of the measures; text that is a number counts as one.
    #expect(out.map { $0["g"] } == [.string("b"), .string("a")])
    #expect(out[0]["__count"] == .number(4) && out[0]["sum_v"] == .number(15) && out[0]["mean_v"] == .number(5) && out[0]["median_v"] == .number(4))
    #expect(out[0]["min_v"] == .number(1) && out[0]["max_v"] == .number(10))
    #expect(out[1]["__count"] == .number(2) && out[1]["sum_v"] == .number(8) && out[1]["median_v"] == .number(4))

    var binned = TransformPlan()
    binned.bins = [.init(field: "v", maxbins: 10, step: nil, start: "b0", end: "b1")]
    let result = try t.transform(rows([["v": 3], ["v": 97], ["v": 50], ["v": 100]]), plan: binned, timeZone: pacific.timeZone)
    #expect(result.bins["b0"] == BinParameters(extent: 3, 100, maxbins: 10))
    #expect(result.rows.map { [$0["b0"]!.number!, $0["b1"]!.number!] } == [[0, 10], [90, 100], [50, 60], [90, 100]])

    var monthly = TransformPlan()
    monthly.dates = ["d"]
    monthly.timeUnits = [.init(field: "d", units: [.year, .month], start: "ym", end: "ym_end")]
    monthly.required = ["ym"]
    let dated = try t.transform([["d": .string("2024-03-09T23:30:00")], ["d": .string("2024-03-10T12:00:00")], ["d": .string("2024-11-03T01:30:00")], ["d": .string("no date")], ["d": .null]],
                                plan: monthly, timeZone: pacific.timeZone)
    #expect(dated.dropped == 2)
    #expect(dated.rows.map { $0["ym"] } == [.date(pacific.make(2024, 2, 1)), .date(pacific.make(2024, 2, 1)), .date(pacific.make(2024, 10, 1))])
    // March 2024 has a day of 23 hours and November one of 25: the month still ends at the next month's midnight.
    #expect(dated.rows.map { $0["ym_end"] } == [.date(pacific.make(2024, 3, 1)), .date(pacific.make(2024, 3, 1)), .date(pacific.make(2024, 11, 1))])
}

@Test func aChartFillsItsContainerWhenAskedTo() throws {
    let spec = #"{"width": "container", "height": "container", "mark": "bar", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative"}}}"#
    var options = ChartOptions()
    options.containerWidth = 480
    options.containerHeight = 260
    let scene = try Chart.compile(json: spec, data: sales, options: options)
    #expect(scene.width == 480 && scene.height == 260)
    #expect(scene.plotSize.width > 400 && scene.plotSize.height > 180)
    options.containerWidth = 900
    #expect(try Chart.compile(json: spec, data: sales, options: options).width == 900)
    // Without a container: 300, as a plot of a continuous scale is by default.
    #expect(try Chart.compile(json: spec, data: sales).plotSize.width == 300)
    // Numbers are the plot's own size; discrete scales step by 20 when no size is given.
    let fixed = try Chart.compile(json: #"{"width": 123, "height": 77, "mark": "point", "encoding": {"x": {"field": "revenue"}, "y": {"field": "revenue"}}}"#, data: sales)
    #expect(fixed.plotSize.width == 123 && fixed.plotSize.height == 77)
    let stepped = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "revenue"}}}"#, data: sales)
    // (Two regions: the third has no revenue and is left out.)
    #expect(stepped.plotSize.width == 40 && stepped.plotSize.height == 300)
}

@Test func tooManyRowsAndMissingRowsAreSaidNotDrawn() throws {
    let many = DataTable(columns: [.init(name: "v", kind: .number)], rows: (0..<5001).map { ["v": .number(Double($0))] })
    let spec = #"{"mark": "bar", "encoding": {"x": {"field": "v", "bin": true}, "y": {"aggregate": "count"}}}"#
    #expect(throws: ChartError.tooManyRows(count: 5001, limit: 5000)) { try Chart.compile(json: spec, data: many) }
    #expect(ChartError.tooManyRows(count: 5001, limit: 5000).localizedDescription.hasPrefix("5001 rows are too many to draw (a chart draws up to 5000)"))
    var options = ChartOptions()
    options.maxRows = 10_000
    #expect(try Chart.compile(json: spec, data: many, options: options).summary == "bar, x = v (binned), y = Count of Records, 10 marks")
    #expect(throws: ChartError.self) { try Chart.compile(json: #"{"data": {"name": "r3"}, "mark": "bar", "encoding": {"x": {"field": "v"}}}"#) }
    do { _ = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "v"}}}"#) } catch {
        #expect(error.localizedDescription == "the spec has no data; add \"data\": {\"values\": [rows]} or {\"name\": \"a result's name\"}")
    }
    // A row without a value is left out and said; an empty result draws axes and says so.
    let scene = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "revenue"}}}"#, data: sales)
    #expect(scene.notes == ["1 row without a value was left out"])
    #expect(marks(scene).count == 3)
    let empty = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "revenue"}, "y": {"field": "revenue"}}}"#, data: DataTable(columns: sales.columns, rows: []))
    #expect(empty.notes == ["there are no rows to draw"] && marks(empty).isEmpty)
}

@Test func aLogarithmicScaleDrawsWhatItHasAPlaceFor() throws {
    let columns: [DataTable.Column] = [.init(name: "region", kind: .text), .init(name: "revenue", kind: .number)]
    func table(_ values: [Double]) -> DataTable {
        DataTable(columns: columns, rows: values.enumerated().map { ["region": .string("r\($0.offset)"), "revenue": .number($0.element)] })
    }
    // Bars: from the low end of the axis, not stacked on a zero the scale does not have.
    let bars = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative", "scale": {"type": "log"}}}}"#, data: table([10, 1000, 100_000]))
    #expect(bars.summary == "bar, x = region, y = revenue, 3 marks")
    // A zero and a value below it have no place: the others are drawn.
    let points = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative", "scale": {"type": "log"}}}}"#, data: table([0, 10, 1000, -5]))
    #expect(marks(points).count == 2)
    // Only values below zero: those.
    let below = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "region", "type": "nominal"}, "y": {"field": "revenue", "type": "quantitative", "scale": {"type": "log"}}}}"#, data: table([-10, -1000, 0]))
    #expect(marks(below).count == 2)
    // A size that has no place is no size (and no number that cannot be one).
    let sized = try Chart.compile(json: #"{"mark": "text", "encoding": {"text": {"field": "region"}, "x": {"field": "region", "type": "nominal"}, "size": {"field": "revenue", "type": "quantitative", "scale": {"type": "log"}}}}"#, data: table([0, 10, 1000]))
    #expect(sized.summary.hasPrefix("text"))
    #expect(EstimatedTextMeasurer().width(of: "abc", fontSize: .nan, bold: false) == 0 && EstimatedTextMeasurer().width(of: "abc", fontSize: .infinity, bold: false) == 0)
    #expect(EstimatedTextMeasurer().width(of: "abc", fontSize: 10, bold: false) == 24)
    // Asked for in words, stacking on such a scale is said.
    #expect(throws: ChartError.self) {
        try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "revenue", "type": "quantitative", "stack": "zero", "scale": {"type": "log"}}}}"#, data: table([10, 100]))
    }
}

@Test func stackedAreasOfThousandsOfGroupsAreSaidNotFilledIn() throws {
    let columns: [DataTable.Column] = [.init(name: "d", kind: .number), .init(name: "c", kind: .text), .init(name: "v", kind: .number)]
    let spec = #"{"mark": "area", "encoding": {"x": {"field": "d", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}, "color": {"field": "c", "type": "nominal"}}}"#
    let many = DataTable(columns: columns, rows: (0..<1_000).map { ["d": .number(Double($0)), "c": .string("c\($0)"), "v": .number(1)] })
    let began = Date()
    #expect(throws: ChartError.tooManyRows(count: 1_000_000, limit: 50_000)) { try Chart.compile(json: spec, data: many) }
    #expect(Date().timeIntervalSince(began) < 5)
    // Some groups at some places: filled in and drawn.
    let some = DataTable(columns: columns, rows: (0..<200).map { ["d": .number(Double($0 % 50)), "c": .string("c\($0 % 7)"), "v": .number(1)] })
    #expect(try Chart.compile(json: spec, data: some).summary.contains("7 areas"))
}

@Test func wholeNumbersBeyondWhatADoubleHoldsStayApartAsCategories() throws {
    // Identifiers of 16 digits and more: two that are one apart are the same Double.
    let table = DataTable(columns: [.init(name: "id", kind: .number), .init(name: "n", kind: .number)],
                          cells: [["9007199254740992", "1"], ["9007199254740993", "2"], ["12", "3"], ["-170141183460469231731687303715884105727", "4"], ["9007199254740992", "5"]])
    let bars = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "id", "type": "nominal"}, "y": {"field": "n", "type": "quantitative", "aggregate": "sum"}}}"#, data: table)
    #expect(marks(bars).count == 4)
    let said = marks(bars).compactMap(\.description).joined(separator: " | ")
    #expect(said.contains("9007199254740993") && said.contains("9007199254740992"), "\(said)")
    // In their order as numbers, and still numbers where a number is asked for.
    #expect([DataValue.string("9007199254740993"), .number(12), .string("-170141183460469231731687303715884105727"), .string("9007199254740992"), .string("10000000000000000000")]
        .sorted(by: DataValue.ascending).map(\.text) == ["-170141183460469231731687303715884105727", "12", "9007199254740992", "9007199254740993", "10000000000000000000"])
    let points = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "id", "type": "quantitative"}, "y": {"field": "n", "type": "quantitative"}}}"#, data: table)
    #expect(marks(points).count == 5)
    // What a Double holds exactly is a number as before.
    #expect(DataTable(columns: [.init(name: "id", kind: .number)], cells: [["9007199254740992"], ["1e300"], ["4503599627370496.5"], ["18014398509481984"]]).rows.map { $0["id"] }
        == [.number(9007199254740992), .number(1e300), .number(4503599627370496.5), .number(18014398509481984)])
}

@Test func valuesThatAreNoNumberAreOneCategory() throws {
    let table = DataTable(columns: [.init(name: "x", kind: .number), .init(name: "n", kind: .number)],
                          rows: [["x": .number(.nan), "n": .number(1)], ["x": .number(.nan), "n": .number(2)], ["x": .number(1), "n": .number(3)], ["x": .number(.nan), "n": .number(4)]])
    let bars = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "x", "type": "nominal"}, "y": {"field": "n", "type": "quantitative", "aggregate": "sum"}}}"#, data: table)
    #expect(marks(bars).count == 2)
    let coloured = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "n", "type": "quantitative"}, "y": {"field": "n", "type": "quantitative"}, "color": {"field": "x", "type": "nominal"}}}"#, data: table)
    #expect(marks(coloured).count == 4)
    #expect(Set(marks(coloured).map { "\(String(describing: $0.fill)) \(String(describing: $0.stroke))" }).count == 2)
}

@Test func aValueWithASemicolonInItIsOneLineOfTheReadout() throws {
    let table = DataTable(columns: [.init(name: "place", kind: .text), .init(name: "n", kind: .number)],
                          rows: [["place": .string("Delft; the Netherlands"), "n": .number(3)], ["place": .string("Utrecht"), "n": .number(5)]])
    let scene = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "place", "type": "nominal"}, "y": {"field": "n", "type": "quantitative"}}}"#, data: table)
    let lines = SceneHitTester(scene: scene).targets.filter { $0.markName == "marks" }.map(\.lines)
    #expect(lines.sorted { $0[0] < $1[0] } == [["place: Delft; the Netherlands", "n: 3"], ["place: Utrecht", "n: 5"]])
    // What is said to someone who cannot see it is one sentence as before.
    #expect(marks(scene).compactMap(\.description).sorted() == ["place: Delft; the Netherlands; n: 3", "place: Utrecht; n: 5"])
}

@Test func aColourForEveryRowIsLookedUpAndNotSearchedFor() throws {
    // As many colours as rows, at the most rows a chart draws: about as quick as without them, and not the square of it.
    let rows: [DataRow] = (0..<5_000).map { ["d": .number(Double($0)), "c": .string("category number \($0)"), "v": .number(Double($0 % 97))] }
    let table = DataTable(columns: [.init(name: "d", kind: .number), .init(name: "c", kind: .text), .init(name: "v", kind: .number)], rows: rows)
    func seconds(_ spec: String) throws -> Double {
        let began = Date()
        #expect(try Chart.compile(json: spec, data: table).summary.hasSuffix("5000 marks"))
        return Date().timeIntervalSince(began)
    }
    let plain = try seconds(#"{"mark": "point", "encoding": {"x": {"field": "d", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}}}"#)
    let coloured = try seconds(#"{"mark": "point", "encoding": {"x": {"field": "d", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"}, "color": {"field": "c", "type": "nominal"}, "shape": {"field": "c", "type": "nominal"}}}"#)
    #expect(coloured < plain * 4 + 0.2, "\(coloured) s with a colour and a shape for every row, \(plain) s without")
}

@Test func theSummaryAndTheMarksReadoutsSayWhatIsShown() throws {
    let scene = try Chart.compile(json: #"{"mark": "bar", "encoding": {"x": {"field": "region"}, "y": {"field": "revenue", "aggregate": "sum"}, "color": {"field": "product"}}}"#, data: sales)
    #expect(scene.summary == "bar, x = region, y = Sum of revenue, color = product, 4 marks")
    #expect(marks(scene).compactMap(\.description).sorted() == ["region: East; Sum of revenue: 0; product: Coffee", "region: North; Sum of revenue: 12; product: Tea",
                                                                 "region: North; Sum of revenue: 7.5; product: Coffee", "region: South; Sum of revenue: 30; product: Tea"])
    #expect(marks(scene).allSatisfy { $0.datum?["sum_revenue"] != nil })
    #expect(scene.encoding?.x?.field == "region" && scene.encoding?.y?.isNumeric == true)
    let line = try Chart.compile(json: #"{"mark": "line", "encoding": {"x": {"field": "day", "timeUnit": "yearmonth"}, "y": {"field": "revenue", "aggregate": "mean"}}}"#, data: sales)
    #expect(line.summary == "line, x = day (year-month), y = Mean of revenue, 1 line through 2 points")
    #expect(marks(line).first?.description == "day (year-month): Jan 2024; Mean of revenue: 21")
    // The tooltip channel says what the readout shows instead.
    let tip = try Chart.compile(json: #"{"mark": "point", "encoding": {"x": {"field": "revenue"}, "y": {"field": "revenue"}, "tooltip": [{"field": "product"}, {"field": "day", "type": "temporal"}]}}"#, data: sales)
    #expect(marks(tip).first?.description == "product: Tea; day: Jan 01, 2024")
    // Titles and legends as asked for.
    let titled = try Chart.compile(json: #"{"title": "By region", "mark": "bar", "encoding": {"x": {"field": "region", "title": "Where"}, "y": {"field": "revenue", "axis": {"title": "Money", "format": "$,.0f"}}, "color": {"field": "product", "legend": {"title": "What"}}}}"#, data: sales)
    #expect(texts(titled, role: "title-text") == ["By region"])
    #expect(texts(titled, role: "axis-title") == ["Where", "Money"])
    #expect(texts(titled, role: "legend-title") == ["What"] && texts(titled, role: "legend-label") == ["Coffee", "Tea"])
    #expect(texts(titled, role: "axis-label").contains("$30"))
}

@Test func theChooserPicksAChartFromTheColumns() throws {
    func c(_ name: String, _ kind: ColumnKind, _ distinct: Int? = nil) -> DataTable.Column { .init(name: name, kind: kind, distinct: distinct) }
    func kind(_ columns: [DataTable.Column], _ rows: Int) -> String? { ChartChooser.choose(columns: columns, rowCount: rows)?.kind }
    #expect(kind([c("day", .date, 90), c("revenue", .number, 88)], 90) == "line")
    #expect(kind([c("day", .date, 30), c("region", .text, 4), c("revenue", .number)], 120) == "lines")
    #expect(kind([c("region", .text, 12), c("revenue", .number)], 12) == "bar")
    #expect(kind([c("weekday", .text, 7), c("slot", .text, 3), c("load", .number)], 21) == "heat map")
    #expect(kind([c("height", .number), c("weight", .number)], 200) == "scatter")
    #expect(kind([c("price", .number, 180)], 200) == "histogram")
    #expect(kind([c("status", .text, 3)], 500) == "bar")
    // Nothing to draw: a single value, one row, a name for every row, an id and nothing else, dates alone.
    #expect(kind([c("total", .number)], 1) == nil)
    #expect(kind([c("a", .number), c("b", .number), c("c", .text)], 1) == nil)
    #expect(kind([c("name", .text, 500)], 500) == nil)
    #expect(kind([c("order_id", .number, 40), c("note", .text, 40)], 40) == nil)
    #expect(kind([c("day", .date, 10)], 10) == nil)
    #expect(kind([], 10) == nil)
    // Many categories lie on their side; rows that share a category are added up; a category of many values is not a colour.
    let bars = try #require(ChartChooser.choose(columns: [c("country", .text, 25), c("population", .number)], rowCount: 25))
    #expect(bars.spec.layers[0].def(.y)?.field == "country" && bars.spec.layers[0].def(.x)?.aggregate == nil)
    let summed = try #require(ChartChooser.choose(columns: [c("region", .text, 4), c("revenue", .number)], rowCount: 40))
    #expect(summed.spec.layers[0].def(.y)?.aggregate == .sum && summed.spec.layers[0].def(.x)?.sort == SortDef.none)
    #expect(kind([c("day", .date, 30), c("customer", .text, 28), c("revenue", .number)], 600) == "line")
    #expect(kind([c("id", .number, 50), c("score", .number, 30)], 50) == "histogram")
    // The spec is JSON that reads back, has no data of its own, and draws with the result's rows.
    let choice = try #require(ChartChooser.choose(for: sales))
    #expect(choice.kind == "lines")
    #expect(try VegaLiteSpec(json: choice.json) == choice.spec)
    #expect(choice.spec.data == .supplied && choice.spec.width == .container)
    var options = ChartOptions()
    options.containerWidth = 500
    let scene = try Chart.compile(spec: choice.spec, data: sales, options: options)
    #expect(scene.width == 500)
    #expect(scene.summary == "line, x = day, y = revenue, color = region, 3 lines through 4 points")
}

// What a spec or a result can hold that is no number to count with: none of it may end the process.

@Test func aLineOverDatesDrawsAlsoWhenOneOfThemIsNoDate() throws {
    let table = DataTable(columns: [.init(name: "month", kind: .text), .init(name: "n", kind: .number)],
                          rows: [["month": .string("Jan 2024"), "n": .number(1)], ["month": .string("2024-02-01"), "n": .number(2)], ["month": .string("2024-03-01"), "n": .number(3)]])
    let scene = try Chart.compile(json: #"{"mark":"line","encoding":{"x":{"field":"month","type":"temporal"},"y":{"field":"n","type":"quantitative"}}}"#, data: table)
    #expect(scene.width > 0)
}

@Test func anAxisOfDatesWithNoTicksAskedForHasNone() throws {
    let table = DataTable(columns: [.init(name: "d", kind: .text), .init(name: "n", kind: .number)],
                          rows: [["d": .string("2024-01-01"), "n": .number(1)], ["d": .string("2024-06-01"), "n": .number(2)]])
    let scene = try Chart.compile(json: #"{"mark":"line","encoding":{"x":{"field":"d","type":"temporal","axis":{"tickCount":0}},"y":{"field":"n","type":"quantitative"}}}"#, data: table)
    #expect(scene.width > 0)
}

@Test func aBinStepFarTooSmallForTheValuesIsNotTaken() throws {
    let table = DataTable(columns: [.init(name: "v", kind: .number)], rows: rows([["v": 0], ["v": 1000]]))
    for step in ["1e-300", "0.0001"] {
        let scene = try Chart.compile(json: #"{"mark":"bar","encoding":{"x":{"field":"v","bin":{"step":\#(step)}},"y":{"aggregate":"count"}}}"#, data: table)
        #expect(marks(scene).count <= 1000, "step \(step)")
    }
    // A step that fits is the step.
    #expect(BinParameters(extent: 0, 1000, step: 100).step == 100 && BinParameters(extent: 0, 1000, step: 0.0001).step != 0.0001)
}

@Test func valuesThatAreInfiniteAreLeftOutLikeMissingOnes() throws {
    let histogram = #"{"mark":"bar","encoding":{"x":{"field":"v","bin":true},"y":{"aggregate":"count"}}}"#
    let only = DataTable(columns: [.init(name: "v", kind: .number)], rows: [["v": .number(.infinity)], ["v": .number(.infinity)], ["v": .null]])
    _ = try? Chart.compile(json: histogram, data: only)
    let mixed = DataTable(columns: [.init(name: "v", kind: .number)], rows: [["v": .number(1)], ["v": .number(2)], ["v": .number(9)], ["v": .number(-.infinity)]])
    let scene = try Chart.compile(json: histogram, data: mixed)
    #expect(!marks(scene).isEmpty)
    #expect(InMemoryTransformer.valid(.number(.infinity)) == nil && InMemoryTransformer.valid(.number(-.infinity)) == nil && InMemoryTransformer.valid(.number(2)) == 2)
}

@Test(.timeLimit(.minutes(1))) func valuesTheSmallestNumbersApartAreBinnedAndTheBinningEnds() throws {
    for (lo, hi) in [(0.0, 5e-324), (1e-323, 1e-323), (-5e-324, 5e-324)] {
        let bins = BinParameters(extent: lo, hi, maxbins: 10)
        #expect(bins.step > 0 && bins.step.isFinite && bins.boundaries.count <= 12, "\(lo) to \(hi): \(bins.step)")
    }
    let table = DataTable(columns: [.init(name: "v", kind: .number)], rows: rows([["v": 0], ["v": 5e-324]]))
    let scene = try Chart.compile(json: #"{"mark":"bar","encoding":{"x":{"field":"v","bin":true},"y":{"aggregate":"count"}}}"#, data: table)
    #expect(scene.width > 0)
}
