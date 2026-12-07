// The ports of d3's and Vega's algorithms (Sources/VegaLite/Ported) against what the JavaScript
// originals give: Fixtures/ported.json is written by scripts/chart-fixtures.sh, which runs the
// originals themselves. Times are in America/Los_Angeles, so that the cases around the change
// to and from summer time (10 March and 3 November 2024) mean the same everywhere.
import Foundation
import Testing
@testable import VegaLite

let fixtures: JSONValue = {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ported.json")
    return try! JSONValue(parsing: String(contentsOf: url, encoding: .utf8))
}()

let pacific = JSDate(timeZone: TimeZone(identifier: "America/Los_Angeles")!)

extension JSONValue {
    var numbers: [Double] { (array ?? []).map { $0.number ?? .nan } }
    var strings: [String] { (array ?? []).map { $0.string ?? "" } }
    func n(_ key: String) -> Double { self[key]?.number ?? .nan }
    func list(_ key: String) -> [JSONValue] { self[key]?.array ?? [] }
}

func close(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool {
    if a.isNaN && b.isNaN { return true }
    return abs(a - b) <= tolerance * max(1, abs(a), abs(b))
}

func close(_ a: [Double], _ b: [Double], _ tolerance: Double = 1e-9) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { close($0, $1, tolerance) }
}

@Test func ticksAndNiceDomainsAreD3s() {
    for c in fixtures.list("ticks") {
        let got = D3Array.ticks(c.n("a"), c.n("b"), c.n("c"))
        #expect(got == c["v"]!.numbers, "ticks(\(c.n("a")), \(c.n("b")), \(c.n("c")))")
    }
    for c in fixtures.list("nice") {
        var s = ContinuousScale(kind: .linear, domain: [c.n("a"), c.n("b")], range: [0, 1])
        s.nice(count: c.n("c"))
        #expect(s.domain == c["v"]!.numbers, "nice(\(c.n("a")), \(c.n("b")), \(c.n("c")))")
    }
}

@Test func tickLabelsAreFormattedAsVegaFormatsThem() {
    for c in fixtures.list("span") {
        let ticks = D3Array.ticks(c.n("a"), c.n("b"), c.n("c"))
        guard let f = VegaFormat.formatSpan(c.n("a"), c.n("b"), c.n("c"), c["s"]?.string) else { Issue.record("no format \(c)"); continue }
        #expect(ticks.map(f) == c["v"]!.strings, "formatSpan(\(c.n("a")), \(c.n("b")), \(c.n("c")), \(c["s"]?.string ?? "nil"))")
    }
}

@Test func numbersAreWrittenAsJavaScriptWritesThem() {
    for c in fixtures.list("js") {
        guard let x = c["x"]?.number else { continue }
        #expect(JSNumber.string(x) == c["s"]!.string, "String(\(x))")
        #expect(JSNumber.toFixed(x, 0) == c["f0"]!.string, "\(x).toFixed(0)")
        #expect(JSNumber.toFixed(x, 2) == c["f2"]!.string, "\(x).toFixed(2)")
        #expect(JSNumber.toFixed(x, 7) == c["f7"]!.string, "\(x).toFixed(7)")
        #expect(JSNumber.toExponential(x) == c["e"]!.string, "\(x).toExponential()")
        #expect(JSNumber.toExponential(x, 3) == c["e3"]!.string, "\(x).toExponential(3)")
        #expect(JSNumber.toPrecision(x, 1) == c["p1"]!.string, "\(x).toPrecision(1)")
        #expect(JSNumber.toPrecision(x, 4) == c["p4"]!.string, "\(x).toPrecision(4)")
        #expect(JSNumber.toPrecision(x, 12) == c["p12"]!.string, "\(x).toPrecision(12)")
    }
}

@Test func formatSpecifiersAreD3s() {
    let values = fixtures["values"]!.numbers
    for c in fixtures.list("format") {
        let spec = c["s"]!.string!
        guard let f = D3Format.format(spec) else { Issue.record("format \(spec) not read"); continue }
        for (x, want) in zip(values, c["v"]!.strings) {
            #expect(f(x) == want, "format(\"\(spec)\")(\(x))")
        }
    }
    for c in fixtures.list("float") {
        guard let f = VegaFormat.formatFloat(c["s"]?.string) else { Issue.record("formatFloat not read"); continue }
        for (x, want) in zip(values, c["v"]!.strings) {
            #expect(f(x) == want, "formatFloat(\(c["s"]?.string ?? "nil"))(\(x))")
        }
    }
    #expect(FormatSpecifier("nonsense!") == nil)
    #expect(FormatSpecifier(".f") == nil)
}

@Test func logAndSqrtScalesAreD3s() {
    for c in fixtures.list("log") {
        var s = ContinuousScale(kind: .log, domain: [c.n("a"), c.n("b")], range: [0, 300])
        #expect(close(s.ticks(count: c.n("c")), c["ticks"]!.numbers), "log ticks \(c.n("a"))…\(c.n("b")) \(c.n("c"))")
        #expect(close([c.n("a"), c.n("b"), (c.n("a") * c.n("b")).squareRoot()].map { s($0) }, c["at"]!.numbers))
        s.nice()
        #expect(close(s.domain, c["nice"]!.numbers), "log nice \(c.n("a"))…\(c.n("b"))")
    }
    for c in fixtures.list("sqrt") {
        let a = c.n("a"), b = c.n("b")
        let s = ContinuousScale(kind: .sqrt, domain: [a, b], range: [0, 200])
        #expect(close([a, b, (a + b) / 2, 1, 50].map { s($0) }, c["at"]!.numbers))
        #expect(s.ticks(count: 5) == c["ticks"]!.numbers)
    }
}

@Test func timeTicksAndTheirLabelsAreD3sAcrossSummerTimeAndMonthEnds() {
    let time = VegaTime(pacific)
    let label = time.multiFormat()
    for c in fixtures.list("time") {
        var s = ContinuousScale(kind: .time, domain: [c.n("a"), c.n("b")], range: [0, 1], date: pacific)
        let ticks = s.ticks(count: c.n("c"))
        #expect(ticks == c["ticks"]!.numbers, "time ticks \(c.n("a"))…\(c.n("b")) \(c.n("c"))")
        #expect(ticks.map(label) == c["labels"]!.strings, "time labels \(c.n("a"))…\(c.n("b")) \(c.n("c"))")
        s.nice(count: c.n("c"))
        #expect(s.domain == c["nice"]!.numbers, "time nice \(c.n("a"))…\(c.n("b")) \(c.n("c"))")
    }
}

@Test func timesAreFormattedFlooredAndSteppedAsInJavaScript() {
    let moments = fixtures["moments"]!.numbers
    let format = D3TimeFormat(pacific), time = VegaTime(pacific)
    for c in fixtures.list("timeFormat") {
        let spec = c["s"]!.string!
        #expect(moments.map { format.string($0, spec) } == c["v"]!.strings, "timeFormat(\"\(spec)\")")
    }
    for c in fixtures.list("floor") {
        let units = c["u"]!.strings.compactMap(TimeUnitPart.init)
        let floor = time.floor(units)
        #expect(moments.map(floor) == c["v"]!.numbers, "timeFloor(\(units.map(\.rawValue)))")
        let step = time.interval(units.last!)
        #expect(moments.map { step.offset(floor($0), 1) } == c["end"]!.numbers, "end of \(units.map(\.rawValue))")
        #expect(VegaTime.specifier(units) == c["spec"]!.string)
        #expect(VegaTime.specifier(units, ["year-month": "%b %Y ", "year-month-date": "%b %d, %Y "]) == c["vl"]!.string)
    }
    for c in fixtures.list("offset") {
        let unit = TimeUnitPart(rawValue: c["u"]!.string!)!
        let interval = time.interval(unit), k = Int(c.n("k"))
        #expect(moments.map { interval.offset($0, k) } == c["v"]!.numbers, "\(unit) offset \(k)")
        #expect(moments.map(interval.floor) == c["floor"]!.numbers, "\(unit) floor")
        #expect(moments.map(interval.ceil) == c["ceil"]!.numbers, "\(unit) ceil")
    }
    for c in fixtures.list("parse") {
        #expect(pacific.parse(c["s"]!.string!) == c["v"]!.number, "Date.parse(\"\(c["s"]!.string!)\")")
    }
    #expect(pacific.parse("yesterday") == nil)
    // A result's date is local midnight; JavaScript reads the bare date as UTC.
    #expect(pacific.parseLocal("2024-03-10") == pacific.make(2024, 2, 10))
    #expect(pacific.parseLocal("2024-03-10 14:30:00") == pacific.make(2024, 2, 10, 14, 30))
}

@Test func bandScalesStepAsVegas() {
    for c in fixtures.list("band") {
        let n = Int(c.n("n"))
        let domain = (0..<n).map { DataValue.string("v\($0)") }
        let s = BandScale(domain: domain, range: [c.n("r0"), c.n("r1")], paddingInner: c.n("pi"), paddingOuter: c.n("po"))
        #expect(close(s.step, c.n("step")) && close(s.bandwidth, c.n("bw")), "band \(c)")
        #expect(close(domain.map { s($0)! }, c["at"]!.numbers), "band positions \(c)")
    }
    #expect(bandSpace(4, 0.1, 0.05) == 4)
    #expect(bandSpace(0, 0.1, 0.05) == 0)
}

@Test func binsAreVegas() {
    for c in fixtures.list("bin") {
        let b = BinParameters(extent: c.n("a"), c.n("b"), maxbins: Int(c.n("m")))
        let want = c["v"]!
        #expect(close(b.start, want.n("start")) && close(b.stop, want.n("stop")) && close(b.step, want.n("step")), "bin \(c.n("a"))…\(c.n("b")) maxbins \(c.n("m"))")
    }
    let b = BinParameters(extent: 0, 100, maxbins: 10)
    #expect(b.bin(0) == 0 && b.bin(9.99) == 0 && b.bin(10) == 10 && b.bin(100) == 90)
    #expect(b.boundaries == [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100])
}

@Test func colourSchemesAndInterpolationAreVegas() {
    for c in fixtures.list("scheme") {
        let f = ColorScheme.continuous(c["n"]!.string!)!
        #expect([0, 0.1, 0.25, 0.5, 0.731, 1].map { f($0).css } == c["v"]!.strings, "scheme \(c["n"]!.string!)")
    }
    for c in fixtures.list("discrete") {
        #expect(ColorScheme.discrete(c["n"]!.string!) == c["v"]!.strings)
    }
    for c in fixtures.list("quantize") {
        #expect(ColorScheme.quantize(ColorScheme.continuous("blues")!, Int(c.n("n"))) == c["v"]!.strings)
    }
    for c in fixtures.list("hcl") {
        let a = ChartColor(c["a"]!.string!)!, b = ChartColor(c["b"]!.string!)!
        let ts = [0, 0.2, 0.5, 0.9, 1]
        #expect(ts.map { D3Interpolate.rgb(a, b)($0).css } == c["rgb"]!.strings)
        #expect(ts.map { D3Interpolate.hcl(a, b)($0).css } == c["hcl"]!.strings, "hcl \(c["a"]!.string!) to \(c["b"]!.string!)")
    }
    #expect(ChartColor("#4c78a8")?.css == "rgb(76, 120, 168)")
    #expect(ChartColor("not a colour") == nil)
    #expect(ChartColor("transparent")?.opacity == 0)
}
