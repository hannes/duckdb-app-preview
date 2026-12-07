// Charts of a conversation's results: the switch on a result table that shows the rows as a
// chart, what is kept of it with the conversation, and the way from a result's rows to the
// table a chart is compiled from. The chart itself is chosen and compiled in VegaLite (no
// model involved); drawing is the app's (ChartViews).
//
// The rows are read from the result as it is kept, up to `AskCharts.maxRows`; nothing is
// computed over more than that here. When charts of larger results are wanted, this is where
// a transformer that asks DuckDB (read-only, through the session's gate) takes the place of
// reading the rows: `Chart.compile` takes any `ChartTransformer`.
import DuckDBEngine
import Foundation
import VegaLite

/// What is kept of a result's chart: its spec, and whether the chart is shown.
public struct AskChart: Codable, Equatable, Sendable {
    /// The Vega-Lite spec as JSON text. Kept as text: a spec that a later version of the app
    /// no longer draws must not keep the conversation from loading.
    public var spec: String
    public var isShown: Bool

    public init(spec: String, isShown: Bool) {
        self.spec = spec
        self.isShown = isShown
    }
}

public enum AskCharts {
    /// The most rows a chart is drawn from.
    public static let maxRows = 5000

    /// What a chart is told about a result's columns.
    public static func columns(of columns: [ResultColumn]) -> [DataTable.Column] {
        columns.map { column in
            let kind: ColumnKind
            switch column.typeClass {
            case .number: kind = .number
            case .boolean: kind = .boolean
            case .text: kind = .text
            case .temporal:
                // Dates and timestamps are points in time; a time of day or an interval is not.
                let type = column.typeName.uppercased()
                kind = type.hasPrefix("DATE") || type.hasPrefix("TIMESTAMP") ? .date : .text
            case .other: kind = column.typeName.uppercased().hasPrefix("ENUM") || column.typeName.uppercased() == "UUID" ? .text : .other
            case .nested, .binary: kind = .other
            }
            return DataTable.Column(name: column.name, kind: kind)
        }
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case tooManyRows(Int)
        public var errorDescription: String? {
            switch self {
            case .tooManyRows(let count):
                return "\(count.formatted()) rows are too many to draw as they are (a chart draws up to \(AskCharts.maxRows.formatted())). Ask for the numbers grouped, by month or by category, and chart that."
            }
        }
    }

    /// The rows of a result as a chart's table. Throws `Failure.tooManyRows` for a result of
    /// more than `limit` rows: nothing is read then.
    public static func table(of handle: any ResultHandle, limit: Int = maxRows, timeZone: TimeZone = .current) async throws -> DataTable {
        guard handle.rowCount <= limit else { throw Failure.tooManyRows(handle.rowCount) }
        let columns = self.columns(of: handle.columns)
        var cells: [[String?]] = []
        cells.reserveCapacity(handle.rowCount)
        var offset = 0
        while offset < handle.rowCount {
            let page = try await handle.page(offset: offset, count: min(1000, handle.rowCount - offset))
            guard page.rowCount > 0 else { break }
            for row in 0..<page.rowCount {
                cells.append((0..<page.columnCount).map { page.text(row: row, column: $0) })
            }
            offset += page.rowCount
        }
        return DataTable(columns: columns, cells: cells, timeZone: timeZone)
    }

    /// The chart a result is shown as when nobody asked for a particular one; `nil` when the
    /// result is not one a chart says more about than its table.
    /// With the statement and the question, when they are known: of several numbers the one the question
    /// names, else the one the statement orders by, is the one drawn.
    public static func choose(for table: DataTable, sql: String? = nil, question: String? = nil) -> ChartChooser.Choice? {
        ChartChooser.choose(for: table, preferring: preferred(among: table.columns.map(\.name), sql: sql, question: question))
    }

    /// The columns a question names ("revenue by country": revenue) and the one a statement orders by, in that order.
    static func preferred(among columns: [String], sql: String?, question: String?) -> [String] {
        var names: [String] = []
        if let question {
            let asked = " " + question.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined() + " "
            for column in columns {
                let words = column.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined().trimmingCharacters(in: .whitespaces)
                if !words.isEmpty, asked.contains(" " + words + " ") { names.append(column) }
            }
        }
        if let sql, let expression = try? NSRegularExpression(pattern: "\\border\\s+by\\s+\"?([A-Za-z_][A-Za-z0-9_]*)\"?", options: [.caseInsensitive]) {
            let whole = sql as NSString
            if let last = expression.matches(in: sql, range: NSRange(location: 0, length: whole.length)).last {
                let name = whole.substring(with: last.range(at: 1)).lowercased()
                if let column = columns.first(where: { $0.lowercased() == name }), !names.contains(column) { names.append(column) }
            }
        }
        return names
    }

    /// A chart in one line, for a program without a screen: "chart r3: bar, x = region, y = revenue, 12 marks".
    public static func line(id: String, scene: Scene) -> String {
        "chart \(id): \(scene.summary)"
    }
}

// MARK: a chart the model asked for (the `plot` tool)

extension AskCharts {
    /// The width a chart is compiled for where there is no screen: the tool's check of a spec, the command line.
    public static let checkWidth = 640.0
    /// The height a chart gets that names none and has numbers or dates on its y axis.
    static let defaultHeight = 240.0

    /// The chart argument's JSON Schema, for a runtime that holds the model's tool calls to a grammar: an object, and
    /// nothing more. Holding the mark and a channel's type to the ones that are drawn was tried and taken out again:
    /// the helper's grammar wants the named members of an object in ONE order (the schema's, which is sent sorted by
    /// name: encoding before mark, aggregate before field), and a 9B model that writes "mark" first, as every
    /// Vega-Lite example does, can then no longer write "encoding" at all. Measured with Qwen3.5 9B: three requests,
    /// every spec right in intent and broken by the grammar into {"mark": "bar", "encoding.x": ...}. What may stand
    /// in a spec is checked when it is read, with words the model repairs from.
    public static let schema = "{\"type\":\"object\"}"

    /// No spec, or the word for "you choose".
    public static func isAuto(_ chart: String?) -> Bool {
        guard let chart = chart?.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'")) else { return true }
        return chart.isEmpty || chart.lowercased() == "auto" || chart == "{}" || chart.lowercased() == "null"
    }

    /// A spec as the model wrote it, as it is kept: the rows are the result's (a `data` member and `$schema` go),
    /// it is as wide as its place, and as high as the app's own charts when it names no height and its y axis
    /// has no categories (those take a step each). Throws `SpecError` with what is wrong.
    public static func prepared(_ text: String, for table: DataTable) throws -> String {
        // (A spec that came as a JSON string of a spec is the spec.)
        var value: JSONValue
        do { value = try JSONValue(parsing: text) } catch { _ = try VegaLiteSpec(json: text); throw error }
        if let inner = value.string, inner.trimmingCharacters(in: .whitespaces).hasPrefix("{"), let parsed = try? JSONValue(parsing: inner) { value = parsed }
        guard var members = value.members else { _ = try VegaLiteSpec(json: value); return text }
        members = binned(nested(members), for: table)
        members.removeAll { $0.key == "data" || $0.key == "$schema" || $0.key == "width" }
        members.insert((key: "width", value: .string("container")), at: 0)
        let spec = try VegaLiteSpec(json: .object(members))
        if spec.height == nil {
            let y = spec.layers.compactMap { $0.def(.y) }.first
            let kind = y?.field.flatMap { field in table.columns.first { $0.name == field }?.kind }
            let computed = y?.aggregate != nil || y?.bin != nil || y?.timeUnit != nil
            let discrete = y?.type?.isDiscrete ?? (y != nil && !computed && (kind == .text || kind == .boolean))
            if !discrete { members.insert((key: "height", value: .number(defaultHeight)), at: 1) }
        }
        return JSONValue.object(members).text(pretty: true)
    }

    /// Members written as paths are put where they point: {"mark": "line", "encoding.x": {...}, "encoding.y.field": "n"} is
    /// {"mark": "line", "encoding": {"x": {...}, "y": {"field": "n"}}}. (What Qwen3.5 9B wrote in most of its attempts in the
    /// first run with the real model, and goes on writing once a conversation holds such a call.)
    static func nested(_ members: [(key: String, value: JSONValue)]) -> [(key: String, value: JSONValue)] {
        guard members.contains(where: { $0.key.hasPrefix("encoding.") }) else { return members }
        func put(_ value: JSONValue, at path: ArraySlice<String>, into object: JSONValue?) -> JSONValue {
            guard let name = path.first else { return value }
            var inner = object?.members ?? []
            if let index = inner.firstIndex(where: { $0.key == name }) { inner[index].value = put(value, at: path.dropFirst(), into: inner[index].value) }
            else { inner.append((key: name, value: put(value, at: path.dropFirst(), into: nil))) }
            return .object(inner)
        }
        var encoding = members.first { $0.key == "encoding" }?.value
        for member in members where member.key.hasPrefix("encoding.") {
            encoding = put(member.value, at: member.key.split(separator: ".").map(String.init).dropFirst(), into: encoding)
        }
        var out = members.filter { !$0.key.hasPrefix("encoding.") && $0.key != "encoding" }
        if let encoding { out.append((key: "encoding", value: encoding)) }
        return out
    }

    /// From how many different values of a number bars that count the rows at each value are taken for a histogram.
    static let histogramFrom = 20

    /// Bars that count the rows at each value of one number: {"mark": "bar", "encoding": {"x": {"field": "body_mass_g",
    /// "type": "quantitative"}, "y": {"aggregate": "count"}}}. The channel the number stands on and its column; `nil` for
    /// any other chart. (What Qwen3.5 9B writes for "a histogram of": the count is there and the bins are not.)
    static func countedNumber(_ members: [(key: String, value: JSONValue)]) -> (channel: String, field: String)? {
        let spec = JSONValue.object(members)
        guard (spec["mark"]?.string ?? spec["mark"]?["type"]?.string) == "bar", let encoding = spec["encoding"] else { return nil }
        for (channel, other) in [("x", "y"), ("y", "x")] {
            guard let value = encoding[channel], let count = encoding[other], count["aggregate"]?.string == "count", count["field"] == nil,
                  let field = value["field"]?.string, value["bin"] == nil, value["aggregate"] == nil, value["timeUnit"] == nil,
                  value["type"] == nil || value["type"]?.string == "quantitative" else { continue }
            return (channel, field)
        }
        return nil
    }

    /// The same of a spec as the model wrote it.
    static func countedNumber(ofSpec text: String?) -> String? {
        guard let text, let members = (try? JSONValue(parsing: text))?.members else { return nil }
        return countedNumber(nested(members))?.field
    }

    /// Such bars over a number column of more than `histogramFrom` different values are drawn as the histogram they were
    /// meant as: the number is binned (344 body masses were 94 bars, one a value). Fewer values stay a bar each.
    static func binned(_ members: [(key: String, value: JSONValue)], for table: DataTable) -> [(key: String, value: JSONValue)] {
        guard let (channel, field) = countedNumber(members), table.columns.first(where: { $0.name == field })?.kind == .number,
              Set(table.rows.compactMap { $0[field] }.filter { !$0.isNull }).count > histogramFrom else { return members }
        func with(_ object: JSONValue?, _ key: String, _ change: (JSONValue?) -> JSONValue) -> JSONValue {
            var inner = object?.members ?? []
            if let index = inner.firstIndex(where: { $0.key == key }) { inner[index].value = change(inner[index].value) } else { inner.append((key: key, value: change(nil))) }
            return .object(inner)
        }
        return with(.object(members), "encoding") { with($0, channel) { with($0, "bin") { _ in .bool(true) } } }.members ?? members
    }

    /// The width of a histogram's bins for numbers from `low` to `high`: about twenty bins, 1, 2 or 5 times a power of ten wide.
    static func binWidth(from low: Double, to high: Double) -> Double? {
        guard low.isFinite, high.isFinite, high > low else { return nil }
        let raw = (high - low) / 20, power = pow(10, (log10(raw)).rounded(.down)), part = raw / power
        return (part < 1.5 ? 1 : part < 3.5 ? 2 : part < 7.5 ? 5 : 10) * power
    }

    /// The scene of a kept spec over a result's rows, as the tool checks it and the command line describes it.
    public static func scene(spec: String, table: DataTable, width: Double = checkWidth) throws -> Scene {
        var options = ChartOptions()
        options.containerWidth = width
        options.maxRows = maxRows
        return try Chart.compile(json: spec, data: table, options: options)
    }

    /// A spec's mark ("bar"; "line+point" for layers) and what stands on its channels (the field; "count" for a
    /// count of rows), for a program that checks a chart without looking at it.
    public static func facts(ofSpec spec: String) -> (mark: String, channels: [String: String])? {
        guard let parsed = try? VegaLiteSpec(json: spec) else { return nil }
        var channels: [String: String] = [:]
        for view in parsed.layers {
            for channel in Channel.allCases where channels[channel.rawValue] == nil {
                guard let def = view.def(channel) else { continue }
                if let field = def.field { channels[channel.rawValue] = field }
                else if let aggregate = def.aggregate { channels[channel.rawValue] = aggregate.rawValue }
            }
        }
        var marks: [String] = []
        for view in parsed.layers where !marks.contains(view.mark.kind.rawValue) { marks.append(view.mark.kind.rawValue) }
        return (marks.joined(separator: "+"), channels)
    }

    /// What is wrong with a spec, in the reader's own words (`SpecError.description`).
    static func words(for error: any Error) -> String {
        if let spec = error as? SpecError { return spec.description }
        if let chart = error as? ChartError { return chart.description }
        return error.localizedDescription
    }

    /// The columns of a result as the model is told them under a chart that was not drawn.
    static func columnWords(_ table: DataTable) -> String {
        table.columns.map { column -> String in
            let kind: String
            switch column.kind {
            case .number: kind = "number"
            case .date: kind = "date"
            case .text: kind = "text"
            case .boolean: kind = "true/false"
            case .other: kind = "other"
            }
            return "\(column.name) (\(kind))"
        }.joined(separator: ", ")
    }

    /// What the model reads when its statement returns more rows than a chart is drawn from: what to do, with one example.
    /// A statement that ends with its own LIMIT of no more rows than the cap: a result of exactly that many rows is
    /// whole, not cut (the model was told to limit, and LIMIT 1000 at a cap of 1,000 came back as "more than 1,000").
    static func limitsItself(_ sql: String, to cap: Int) -> Bool {
        guard let found = sql.range(of: "\\blimit\\s+([0-9]+)\\s*;?\\s*$", options: [.regularExpression, .caseInsensitive]) else { return false }
        return Int(sql[found].filter(\.isNumber)).map { $0 <= cap } ?? false
    }

    /// For bars that count the rows at each value of a number (`histogram`: the column and a width for its bins), the
    /// statement that counts them by bin: told only to "bin a number", the model grouped by the number itself (248 bars).
    static func tooManyRowsWords(count: Int, isCut: Bool, limit: Int, histogram: (field: String, width: Double)? = nil) -> String {
        let first = "No chart was drawn: the statement returns \(isCut ? "more than \(Words.count(count))" : Words.count(count)) rows, and a chart is drawn from at most \(Words.count(limit)). "
        if let histogram {
            let name = AskSQL.identifier(histogram.field), width = histogram.width == histogram.width.rounded() && abs(histogram.width) < 1e15 ? String(Int(histogram.width)) : String(histogram.width)
            return first + "For a histogram, count the rows of each bin in SQL and call plot again with bars of the counts. "
                + "For example: SELECT floor(\(name) / \(width)) * \(width) AS \(name), count(*) AS n FROM <the table> GROUP BY ALL ORDER BY 1, "
                + "with the chart {\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"\(histogram.field)\", \"type\": \"quantitative\"}, \"y\": {\"field\": \"n\", \"type\": \"quantitative\"}}}."
        }
        return first
            + "Make the rows fewer in SQL and call plot again: aggregate (one row for each bar, or for each month of a line), bin a number, or LIMIT to the top rows. "
            + "For example: FROM orders SELECT date_trunc('month', ordered_at) AS month, sum(order_total) AS revenue GROUP BY ALL ORDER BY month."
    }
}
