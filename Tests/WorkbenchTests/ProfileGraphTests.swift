// The execution of a statement as a picture: what stands in a box, where the boxes are, the
// steps of the colours, the ranking and the figures (Workbench/ProfileGraph.swift).
import DuckDBEngine
import Foundation
import Testing
@testable import Workbench

@Suite struct ProfileGraphs {
    static func scan(_ table: String, rows: Int, seconds: Double, scanned: Int? = nil, estimated: Int? = nil, filters: String? = nil) -> OperatorProfile {
        var details = ["Table": "memory.main." + table, "Projections": "a\nb", "Type": "Sequential Scan"]
        if let filters { details["Filters"] = filters }
        return OperatorProfile(name: "SEQ_SCAN", seconds: seconds, rows: rows, rowsScanned: scanned, details: details, estimatedRows: estimated, bytes: 4096)
    }

    /// ORDER_BY over PROJECTION over HASH_GROUP_BY over a join of a filtered big scan, a small scan and a join of two more.
    static let plan: OperatorProfile = {
        let inner = OperatorProfile(name: "HASH_JOIN", seconds: 0.004, rows: 300, details: ["Join Type": "INNER", "Conditions": "c = d"], children: [
            scan("mid", rows: 300, seconds: 0.03), scan("tiny", rows: 3, seconds: 0.0001),
        ])
        let join = OperatorProfile(name: "HASH_JOIN", seconds: 0.1, rows: 5000, details: ["Join Type": "INNER", "Conditions": "a = b"], children: [
            OperatorProfile(name: "FILTER", seconds: 0.02, rows: 900, children: [scan("big", rows: 1_000_000, seconds: 0.6, scanned: 2_000_000, estimated: 1000, filters: "(a > 1)\ncontains(b, 'x')")]),
            scan("small", rows: 10, seconds: 0.001),
            inner,
        ])
        return OperatorProfile(name: "ORDER_BY", seconds: 0.01, rows: 5000, details: ["Order By": "n DESC"], children: [
            OperatorProfile(name: "PROJECTION", seconds: 0, rows: 5000, details: ["Projections": "#0\n#1"], children: [
                OperatorProfile(name: "HASH_GROUP_BY", seconds: 0.25, rows: 5000, details: ["Groups": "#0", "Aggregates": "count_star()"], children: [join]),
            ]),
        ])
    }()
    static let trace = ExecutionTrace(kind: .run, operators: plan, statistics: RunStatistics(
        seconds: 0.4, cpuSeconds: 1.2, rowsReturned: 5000,
        metrics: ["total_rows_scanned": "2000313", "peak_buffer_memory": "28229632", "total_bytes_read": "0", "total_bytes_written": "1048576"]))

    @Test func operatorsAreSortedIntoKindsAsDuckDBDoes() {
        func kind(_ name: String, leaf: Bool = false, details: [String: String] = [:]) -> OperatorKind { OperatorKind(name: name, isLeaf: leaf, details: details) }
        #expect(kind("SEQ_SCAN") == .scan && kind("TABLE_SCAN") == .scan && kind("COLUMN_DATA_SCAN") == .scan)
        // A scan of a CTE is a CTE, not a scan.
        #expect(kind("CTE_SCAN") == .cte && kind("CTE") == .cte)
        #expect(kind("HASH_JOIN") == .join && kind("CROSS_PRODUCT") == .join && kind("NESTED_LOOP_JOIN") == .join)
        #expect(kind("HASH_GROUP_BY") == .aggregate && kind("UNGROUPED_AGGREGATE") == .aggregate && kind("HASH_DISTINCT") == .aggregate)
        #expect(kind("WINDOW") == .window && kind("ORDER_BY") == .order && kind("TOP_N") == .order)
        #expect(kind("PROJECTION") == .projection && kind("UNION") == .union && kind("FILTER") == .filter)
        // A leaf that reads a function or a table is a scan whatever it is called.
        #expect(kind("READ_CSV_AUTO", leaf: true, details: ["Function": "READ_CSV_AUTO"]) == .scan)
        #expect(kind("INSERT") == .other && kind("READ_CSV_AUTO", leaf: false, details: ["Function": "x"]) == .other)
        #expect(Set(OperatorKind.allCases.map(\.rgb)).count == OperatorKind.allCases.count)
    }

    @Test func aBoxChangesColourAtOneTenAndTwentyFivePercent() {
        #expect(ProfileHeat(fraction: 0) == .none && ProfileHeat(fraction: 0.0099) == .none)
        #expect(ProfileHeat(fraction: 0.01) == .moderate && ProfileHeat(fraction: 0.0999) == .moderate)
        #expect(ProfileHeat(fraction: 0.10) == .high && ProfileHeat(fraction: 0.2499) == .high)
        #expect(ProfileHeat(fraction: 0.25) == .critical && ProfileHeat(fraction: 1) == .critical)
        #expect(ProfileHeat(fraction: .nan) == .none)
        #expect(ProfileHeat.moderate < .critical)
    }

    @Test func aBoxIsCalledAfterItsTableOrItsOperator() {
        #expect(ProfileGraph.prettyName("HASH_GROUP_BY") == "Hash Group By")
        #expect(ProfileGraph.prettyName("CTE_SCAN") == "CTE Scan" && ProfileGraph.prettyName("IE_JOIN") == "IE Join")
        #expect(ProfileGraph.prettyName("") == "Operator")
        #expect(ProfileGraph.source(of: Self.scan("trips", rows: 1, seconds: 0)) == "trips")
        // A dot inside a quoted name belongs to the name.
        #expect(ProfileGraph.source(of: OperatorProfile(name: "SEQ_SCAN", seconds: 0, rows: 0, details: ["Table": "db.main.\"a.b\""])) == "\"a.b\"")
        #expect(ProfileGraph.source(of: OperatorProfile(name: "TABLE_SCAN", seconds: 0, rows: 0, details: ["Function": "READ_PARQUET"])) == "READ_PARQUET")
        #expect(ProfileGraph.source(of: OperatorProfile(name: "HASH_JOIN", seconds: 0, rows: 0, details: ["Conditions": "a = b"])) == nil)

        let graph = ProfileGraph(Self.trace)
        let big = graph.boxes.first { $0.title == "big" }
        #expect(big?.subtitle == "Seq Scan" && big?.kind == .scan && big?.name == "SEQ_SCAN")
        #expect(graph.boxes[0].title == "Order By" && graph.boxes[0].subtitle == nil && graph.boxes[0].path == [] && graph.boxes[0].key == "/ORDER_BY")
    }

    @Test func theRootIsOnTopAndInputsStandSideBySideBelowWithoutTouching() throws {
        let m = ProfileGraph.Metrics()
        let graph = ProfileGraph(Self.trace)
        #expect(graph.boxes.count == 10 && graph.edges.count == 9)
        // Every box is inside the picture, as wide as a box is, and no two overlap.
        for box in graph.boxes {
            #expect(box.frame.x >= m.margin - 0.001 && box.frame.y >= m.margin - 0.001 && box.frame.maxX <= graph.width - m.margin + 0.001 && box.frame.maxY <= graph.height - m.margin + 0.001)
            #expect(box.frame.width == m.boxWidth)
        }
        for (index, box) in graph.boxes.enumerated() {
            for other in graph.boxes[(index + 1)...] { #expect(!box.frame.intersects(other.frame), "\(box.key) and \(other.key)") }
        }
        // An input is under its operator, a gap below its lower edge; several inputs are in their order from left to right, a gap apart or more.
        for box in graph.boxes {
            var right = -Double.infinity
            for child in box.children {
                let frame = graph.boxes[child].frame
                #expect(graph.boxes[child].parent == graph.boxes.firstIndex(of: box))
                #expect(abs(frame.y - (box.frame.maxY + m.verticalGap)) < 0.001)
                #expect(frame.x >= right + m.horizontalGap - 0.001)
                right = frame.maxX
            }
            // The operator stands in the middle above its first and last input; a single input straight below.
            if let first = box.children.first, let last = box.children.last {
                #expect(abs(box.frame.midX - (graph.boxes[first].frame.midX + graph.boxes[last].frame.midX) / 2) < 0.001)
            }
        }
        // The root is the highest box; the chain above the join is one column.
        #expect(graph.boxes.allSatisfy { $0.frame.y >= graph.boxes[0].frame.y })
        #expect(graph.boxes[0].frame.midX == graph.boxes[1].frame.midX && graph.boxes[1].frame.midX == graph.boxes[2].frame.midX)
        // The lines go from the middle of a box's lower edge to the middle of its input's upper edge.
        for edge in graph.edges {
            let from = graph.boxes[edge.from].frame, to = graph.boxes[edge.to].frame
            #expect(edge.startX == from.midX && edge.startY == from.maxY && edge.endX == to.midX && edge.endY == to.y && edge.bend > 0)
        }
        #expect(graph.box(atX: graph.boxes[4].frame.midX, y: graph.boxes[4].frame.y + 1) == 4)
        #expect(graph.box(atX: 1, y: 1) == nil)
    }

    /// A time that is no time (not a number, endless, below zero) counts as none: the others keep their shares.
    @Test func anOperatorsTimeThatIsNoTimeCountsAsNone() {
        for odd in [Double.nan, .infinity, -0.5] {
            let plan = OperatorProfile(name: "PROJECTION", seconds: odd, rows: 1, children: [OperatorProfile(name: "FILTER", seconds: 0.03, rows: 1, children: [OperatorProfile(name: "SEQ_SCAN", seconds: 0.01, rows: 9)])])
            let rows = OperatorTree.rows(of: ExecutionTrace(kind: .run, operators: plan))
            func near(_ a: [Double], _ b: [Double]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-9 } }
            #expect(near(rows.map(\.fraction), [0, 0.75, 0.25]) && near(rows.map(\.share), [0, 1, 1.0 / 3]), "\(odd): \(rows.map(\.fraction)) \(rows.map(\.share))")
            let graph = ProfileGraph(ExecutionTrace(kind: .run, operators: plan))
            #expect(graph.boxes.allSatisfy { $0.fraction.isFinite && (0...1).contains($0.fraction) }, "\(odd): \(graph.boxes.map(\.fraction))")
        }
    }

    /// A plan of very many levels (made up: DuckDB makes none like it) does not end the app: beyond a depth the
    /// operators below are one box that says how many they are, and their time is in it.
    @Test @MainActor func aPlanOfAHundredThousandLevelsIsCutAndNotTheEndOfTheApp() {
        var node = OperatorProfile(name: "SEQ_SCAN", seconds: 0.001, rows: 10)
        for index in 0..<100_000 {
            node = OperatorProfile(name: index % 2 == 0 ? "FILTER" : "HASH_JOIN", seconds: 0.001, rows: 10,
                                   children: index % 2 == 0 ? [node] : [node, OperatorProfile(name: "DUMMY_SCAN", seconds: 0.001, rows: 1)])
        }
        var trace = ExecutionTrace(kind: .run, operators: node, statistics: RunStatistics(seconds: 1, rowsReturned: 10))
        let rows = OperatorTree.rows(of: trace)
        let graph = ProfileGraph(trace)
        #expect(rows.count == graph.boxes.count && graph.boxes.count > OperatorTree.deepest && graph.boxes.count < 3 * OperatorTree.deepest)
        let more = rows.filter { $0.name == OperatorTree.moreName }
        #expect(more.count == 1 && more.first?.details.contains { $0.value.contains("operators below") } == true, "\(more.count)")
        // No time is lost: the fractions still add up to the whole.
        #expect(abs(rows.reduce(0) { $0 + $1.fraction } - 1) < 0.000_1)
        // A plan that is not that deep is as it was.
        #expect(OperatorTree.limited(ProfileGraphs.plan) == ProfileGraphs.plan)
        // (Taken apart level by level: letting go of such a tree in one piece is itself as deep as the tree.)
        trace.operators = OperatorProfile(name: "NONE", seconds: 0, rows: 0)
        while var next = node.children.first {
            node.children.removeAll()
            node = next
            next = OperatorProfile(name: "NONE", seconds: 0, rows: 0)
        }
    }

    /// DuckDB counts no rows for a UNION and, for such a statement, none that were returned: the result is what
    /// its inputs gave together, not nothing.
    @Test func theResultOfAUnionIsWhatItsInputsGave() {
        let union = OperatorProfile(name: "UNION", seconds: 0, rows: 0, children: (0..<3).map { OperatorProfile(name: "PROJECTION", seconds: 0.001, rows: 5 + $0) })
        let graph = ProfileGraph(ExecutionTrace(kind: .run, operators: union, statistics: RunStatistics(seconds: 0.2, rowsReturned: 0)))
        #expect(graph.figures.first { $0.label == "Result rows" }?.value == "18")
        // What DuckDB did count stays.
        let counted = ProfileGraph(ExecutionTrace(kind: .run, operators: union, statistics: RunStatistics(seconds: 0.2, rowsReturned: 7)))
        #expect(counted.figures.first { $0.label == "Result rows" }?.value == "7")
    }

    @Test func aPlanOfOneOperatorIsOneBox() {
        let one = ExecutionTrace(kind: .run, operators: OperatorProfile(name: "DUMMY_SCAN", seconds: 0.00002, rows: 1), statistics: RunStatistics(seconds: 0.0001, rowsReturned: 1))
        let graph = ProfileGraph(one)
        let m = ProfileGraph.Metrics()
        #expect(graph.boxes.count == 1 && graph.edges.isEmpty && graph.ranking.count == 1)
        #expect(graph.width == m.boxWidth + 2 * m.margin && graph.height == graph.boxes[0].frame.height + 2 * m.margin)
        #expect(graph.boxes[0].fraction == 1 && graph.boxes[0].heat == .critical && !graph.boxes[0].hasDetails)
        // An operator without time: nothing is coloured or ranked.
        let still = ProfileGraph(ExecutionTrace(kind: .run, operators: OperatorProfile(name: "DUMMY_SCAN", seconds: 0, rows: 1)))
        #expect(!still.isTimed && still.ranking.isEmpty && still.boxes[0].heat == .none && !still.boxes[0].parts.contains { $0.content == .bar })
    }

    @Test func whatStandsInABoxIsInsideItAndInOrder() throws {
        let m = ProfileGraph.Metrics()
        let closed = ProfileGraph(Self.trace)
        for box in closed.boxes {
            var y = m.top
            for part in box.parts {
                #expect(part.y >= y - 0.001 && part.height > 0, "\(box.key)")
                y = part.y + part.height
            }
            #expect(y <= box.frame.height - m.bottom + 0.001)
            #expect(box.parts.first?.content == .heading)
            for metric in box.metrics { #expect(metric.x >= m.leading && metric.x + metric.width <= m.boxWidth - m.trailing + 0.001, "\(box.key) \(metric.label)") }
        }
        // The slow scan: rows, time, what it read, the estimate; its bar; the note; two details on a line each.
        let big = try #require(closed.boxes.first { $0.title == "big" })
        #expect(big.metrics.map(\.label) == ["ROWS", "TIME", "SCANNED", "EST."])
        #expect(big.metrics.map(\.value) == ["1M", "600 ms", "2M", "1K"])
        #expect(big.metrics[0].full == "1,000,000 rows" && big.metrics[2].full.hasPrefix("2,000,000 rows"))
        #expect(big.heat == .critical && abs(big.fraction - 0.6 / 1.0151) < 0.0001)
        #expect(big.parts.map(\.content) == [.heading, .metrics, .bar, .note("1K× more than estimated"), .separator,
                                             .summary(key: "Filters", value: "(a > 1) · contains(b, 'x')"), .summary(key: "Projections", value: "a · b")])
        #expect(big.hasDetails && !big.isOpen)
        #expect(big.description.contains("SEQ_SCAN big") && big.description.contains("600 ms (59%), 1,000,000 rows, 2,000,000 scanned") && big.description.contains("Filters: (a > 1) · contains(b, 'x')"))
        // An operator under 1% of the time is its name and numbers while closed.
        let tiny = try #require(closed.boxes.first { $0.title == "tiny" })
        #expect(tiny.heat == .none && tiny.parts.map(\.content) == [.heading, .metrics] && tiny.hasDetails)
        #expect(tiny.frame.height < big.frame.height)
        let join = try #require(closed.boxes.first { $0.name == "HASH_JOIN" })
        #expect(join.parts.suffix(2).map(\.content) == [.summary(key: "Join Type", value: "INNER"), .summary(key: "Conditions", value: "a = b")])

        // Opened: every detail with its lines, the table in full, the size of the result; the boxes below move down.
        let open = ProfileGraph(Self.trace, open: [big.key, tiny.key, "no/SUCH"])
        let opened = try #require(open.boxes.first { $0.title == "big" })
        #expect(opened.isOpen && opened.frame.height > big.frame.height)
        let lines = opened.parts.map(\.content)
        #expect(Array(lines.dropFirst(4)) == [.separator, .detailKey("Filters"), .detailLine("(a > 1)"), .detailLine("contains(b, 'x')"), .detailKey("Projections"), .detailLine("a"), .detailLine("b"),
                                              .detailKey("Table"), .detailLine("memory.main.big"), .detailKey("Type"), .detailLine("Sequential Scan"), .detailKey("Result size"), .detailLine("4 KB")])
        let openedTiny = try #require(open.boxes.first { $0.title == "tiny" })
        #expect(openedTiny.isOpen && openedTiny.parts.contains { $0.content == .bar })
        for (index, box) in open.boxes.enumerated() {
            for other in open.boxes[(index + 1)...] { #expect(!box.frame.intersects(other.frame)) }
        }
        // A detail of a hundred lines is cut, and says by how much.
        let long = OperatorProfile(name: "PROJECTION", seconds: 1, rows: 1, details: ["Projections": (1...100).map { "column_\($0)" }.joined(separator: "\n")])
        let cut = ProfileGraph(ExecutionTrace(kind: .run, operators: long), open: ["/PROJECTION"]).boxes[0].parts.compactMap { part -> String? in
            if case .detailLine(let line) = part.content { return line } else { return nil }
        }
        #expect(cut.count == m.linesPerDetail && cut.last == "… 77 more lines" && cut[22] == "column_23")
    }

    @Test func longDetailsAreBrokenIntoLines() {
        #expect(ProfileGraph.wrap("short", width: 10) == ["short"])
        #expect(ProfileGraph.wrap("", width: 10) == [""])
        #expect(ProfileGraph.wrap("alpha, beta, gamma, delta", width: 12) == ["alpha, beta,", "gamma, delta"])
        #expect(ProfileGraph.wrap("abcdefghijklmnopqrstuvwxyz", width: 10) == ["abcdefghij", "klmnopqrst", "uvwxyz"])
        let lines = ProfileGraph.wrap("sum(CAST(amount AS DECIMAL(38,2))) FILTER (WHERE (status = 'paid'))", width: 34)
        #expect(lines.allSatisfy { $0.count <= 34 } && lines.joined(separator: " ").replacingOccurrences(of: " ", with: "") == "sum(CAST(amountASDECIMAL(38,2)))FILTER(WHERE(status='paid'))")
    }

    @Test func theSlowestOperatorIsFirstInTheList() {
        let graph = ProfileGraph(Self.trace)
        #expect(graph.isTimed && !graph.isEstimated && graph.notice == nil)
        #expect(graph.ranking.count == graph.boxes.count)
        #expect(graph.ranking.map(\.seconds) == graph.ranking.map(\.seconds).sorted(by: >))
        #expect(graph.ranking[0].title == "big" && graph.ranking[0].subtitle == "Seq Scan" && graph.ranking[0].share == 1 && graph.ranking[0].heat == .critical)
        #expect(graph.ranking[1].title == "Hash Group By" && abs(graph.ranking[1].share - 0.25 / 0.6) < 0.0001)
        #expect(graph.boxes[graph.ranking[0].box].title == "big")
        #expect(abs(graph.ranking.reduce(0) { $0 + $1.fraction } - 1) < 0.0001)
        // The kinds that occur, with their share: three of four fifths are scans.
        #expect(graph.kinds.map(\.kind) == [.scan, .join, .aggregate, .filter, .order, .projection])
        #expect(graph.kinds[0].count == 4 && abs(graph.kinds[0].seconds - 0.6311) < 0.0001)
        #expect(abs(graph.kinds.reduce(0) { $0 + $1.fraction } - 1) < 0.0001)
    }

    @Test func theLinesAreAsWideAsTheRowsThatFlow() {
        #expect(ProfileGraph.edgeWidth(rows: 0, most: 100) == 1.5 && ProfileGraph.edgeWidth(rows: 100, most: 100) == 6.5)
        #expect(ProfileGraph.edgeWidth(rows: 25, most: 100) == 4 && ProfileGraph.edgeWidth(rows: 5, most: 0) == 1.5)
        let graph = ProfileGraph(Self.trace)
        let widest = graph.edges.max { $0.width < $1.width }
        #expect(widest.map { graph.boxes[$0.to].title } == "big" && widest?.width == 6.5)
    }

    @Test func aFigureThatIsNoWholeNumberIsLeftOut() {
        let odd = ExecutionTrace(kind: .run, operators: Self.plan, statistics: RunStatistics(seconds: 0.4,
            metrics: ["total_rows_scanned": "inf", "peak_buffer_memory": "nan", "total_bytes_read": "1e30", "total_bytes_written": "18446744073709551615"]))
        let labels = ProfileGraph(odd).figures.map(\.label)
        #expect(labels.contains("Total time") && !labels.contains("Peak memory") && !labels.contains("Data written") && !labels.contains("Data read"), "\(labels)")
    }

    @Test func theFiguresAreTheOnesDuckDBsPagesShow() {
        let figures = ProfileGraph(Self.trace).figures
        #expect(figures.map(\.label) == ["Total time", "CPU time", "Result rows", "Rows scanned", "Peak memory", "Data written"])
        #expect(figures.map(\.value) == ["400 ms", "1.20 s", "5,000", "2,000,313", "26.9 MB", "1.0 MB"])
        // Without DuckDB's figures: the operators' own. A plan that begins with a CTE returns what its last input returns.
        let cte = OperatorProfile(name: "CTE", seconds: 0.001, rows: 0, details: ["CTE Name": "paid"], children: [
            Self.scan("a", rows: 100, seconds: 0.01, scanned: 400), OperatorProfile(name: "PROJECTION", seconds: 0.002, rows: 19),
        ])
        let bare = ProfileGraph(ExecutionTrace(kind: .run, operators: cte, statistics: RunStatistics(rowsReturned: 0)))
        #expect(bare.figures.map(\.label) == ["CPU time", "Result rows", "Rows scanned"])
        #expect(bare.figures.map(\.value) == ["13 ms", "19", "400"])
        #expect(bare.boxes[0].title == "paid" && bare.boxes[0].subtitle == "CTE" && !bare.boxes[0].hasDetails)
    }

    @Test func aPlanThatWasNotRunHasNoTimesAndAPreviewSaysWhatItIs() {
        func planned(_ node: OperatorProfile) -> OperatorProfile {
            OperatorProfile(name: node.name, seconds: 0, rows: 0, details: node.details, children: node.children.map(planned), estimatedRows: node.rows + 1)
        }
        let estimated = ProfileGraph(ExecutionTrace(kind: .estimated, operators: planned(Self.plan)))
        #expect(estimated.isEstimated && !estimated.isTimed && estimated.ranking.isEmpty)
        #expect(estimated.notice?.hasPrefix("Not run.") == true)
        #expect(estimated.figures.map(\.label) == ["Operators"] && estimated.figures[0].value == "10")
        #expect(estimated.boxes.allSatisfy { $0.heat == .none && $0.metrics.map(\.label) == ["EST. ROWS"] && !$0.parts.contains { $0.content == .bar } })
        #expect(estimated.kinds.allSatisfy { $0.fraction == 0 })
        // The lines follow the rows the planner expects.
        #expect(estimated.edges.max { $0.width < $1.width }.map { estimated.boxes[$0.to].title } == "big")

        let preview = ProfileGraph(ExecutionTrace(ResultProfile(operators: Self.plan, statistics: RunStatistics(seconds: 0.004), isPreview: true, rowLimit: 1000)))
        #expect(preview.isTimed && preview.notice?.contains("the first 1,000 rows") == true && preview.figures.first?.label == "Total time")
    }

    // MARK: runs of operators that cost nothing

    /// PROJECTION (the result) over ORDER_BY, PROJECTION, PROJECTION (nothing each) over HASH_GROUP_BY over FILTER (nothing) over a scan.
    static let chain: OperatorProfile = {
        let group = OperatorProfile(name: "HASH_GROUP_BY", seconds: 0.3, rows: 40, details: ["Groups": "#0"], children: [
            OperatorProfile(name: "FILTER", seconds: 0.0001, rows: 900, children: [scan("big", rows: 1000, seconds: 0.7)]),
        ])
        return OperatorProfile(name: "PROJECTION", seconds: 0, rows: 40, children: [
            OperatorProfile(name: "ORDER_BY", seconds: 0.0001, rows: 40, details: ["Order By": "n DESC"], children: [
                OperatorProfile(name: "PROJECTION", seconds: 0, rows: 40, children: [
                    OperatorProfile(name: "PROJECTION", seconds: 0.0002, rows: 40, children: [group]),
                ]),
            ]),
        ])
    }()

    @Test func operatorsThatCostNothingOneAfterAnotherAreOneSmallNode() throws {
        let m = ProfileGraph.Metrics()
        let graph = ProfileGraph(ExecutionTrace(kind: .run, operators: Self.chain, statistics: RunStatistics(seconds: 1, rowsReturned: 40)))
        // Every operator is still a box of the model and a row of the list; three of them are not drawn.
        #expect(graph.boxes.count == 7 && graph.ranking.count == 7)
        let run = try #require(graph.runs.first)
        #expect(graph.runs.count == 1 && run.members == [1, 2, 3] && !run.isOpen && run.outline == nil)
        #expect(run.key == graph.boxes[1].key && run.title == "3 operators" && run.kinds == [.order, .projection, .projection])
        #expect(abs(run.seconds - 0.0003) < 1e-9 && run.fraction < 0.01)
        #expect(run.description.contains("Order By") && run.description.contains("Projection"))
        #expect(graph.boxes.map(\.isHidden) == [false, true, true, true, false, false, false])
        #expect(graph.boxes.map(\.run) == [nil, 0, 0, 0, nil, nil, nil])
        // The root, out of which the result comes, keeps its box; one cheap operator alone (the filter) stays a box, a small one.
        #expect(graph.boxes[0].heat == .none && graph.boxes[5].heat == .none && graph.boxes[5].parts.map(\.content) == [.heading, .metrics])
        // The node is one line high, as wide as a box, in the column, a gap under the root and a gap above the next box.
        #expect(run.frame.height == m.runHeight && run.frame.width == m.boxWidth && run.frame.midX == graph.boxes[0].frame.midX)
        #expect(abs(run.frame.y - (graph.boxes[0].frame.maxY + m.verticalGap)) < 0.001)
        #expect(abs(graph.boxes[4].frame.y - (run.frame.maxY + m.verticalGap)) < 0.001)
        // The lines: root to node, node to the group, and on down; none to or from a box that is not drawn in between.
        #expect(graph.edges.count == 4)
        let first = try #require(graph.edges.first { $0.from == 0 }), second = try #require(graph.edges.first { $0.to == 4 })
        #expect(first.endX == run.frame.midX && first.endY == run.frame.y)
        #expect(second.startX == run.frame.midX && second.startY == run.frame.maxY && second.endY == graph.boxes[4].frame.y)
        // A point of the node is the run's, not a box's.
        #expect(graph.run(atX: run.frame.midX, y: run.frame.y + 2) == 0 && graph.box(atX: run.frame.midX, y: run.frame.y + 2) == nil)
        #expect(graph.run(atX: graph.boxes[4].frame.midX, y: graph.boxes[4].frame.y + 2) == nil)
        let visible = graph.boxes.filter { !$0.isHidden }.map(\.frame) + [run.frame]
        for (index, frame) in visible.enumerated() { for other in visible[(index + 1)...] { #expect(!frame.intersects(other)) } }
        #expect(visible.allSatisfy { $0.maxY <= graph.height - m.margin + 0.001 && $0.maxX <= graph.width - m.margin + 0.001 })
    }

    @Test func anOpenedRunIsItsOperatorsUnderAHeader() throws {
        let m = ProfileGraph.Metrics()
        let trace = ExecutionTrace(kind: .run, operators: Self.chain, statistics: RunStatistics(seconds: 1, rowsReturned: 40))
        let closed = ProfileGraph(trace)
        let graph = ProfileGraph(trace, openRuns: [closed.runs[0].key, "no/SUCH"])
        let run = try #require(graph.runs.first)
        #expect(run.isOpen && run.members == [1, 2, 3] && run.key == closed.runs[0].key)
        #expect(graph.boxes.allSatisfy { !$0.isHidden } && graph.boxes.map(\.run) == [nil, 0, 0, 0, nil, nil, nil])
        // The header is above the first member; the outline is around the header and all the members.
        let members = run.members.map { graph.boxes[$0].frame }
        let outline = try #require(run.outline)
        #expect(run.frame.height == m.runHeaderHeight && run.frame.maxY <= members[0].y && run.frame.y > graph.boxes[0].frame.maxY)
        #expect(outline.y <= run.frame.y && outline.x <= members[0].x - m.runOutset + 0.001 && outline.maxX >= members[0].maxX + m.runOutset - 0.001)
        #expect(members.allSatisfy { $0.y >= outline.y && $0.maxY <= outline.maxY })
        #expect(!outline.intersects(graph.boxes[0].frame) && !outline.intersects(graph.boxes[4].frame))
        // The members are a column of boxes with lines between them; the picture is higher than the closed one.
        for (index, box) in graph.boxes.enumerated() { for other in graph.boxes[(index + 1)...] { #expect(!box.frame.intersects(other.frame)) } }
        #expect(graph.edges.count == 6 && graph.height > closed.height)
        #expect(graph.edges.first { $0.from == 0 }?.endY == run.frame.y)
        #expect(graph.edges.contains { $0.from == 1 && $0.to == 2 && $0.startY == members[0].maxY && $0.endY == members[1].y })
        #expect(graph.edges.contains { $0.from == 3 && $0.to == 4 })
        // The header closes it; a member is a box to click.
        #expect(graph.run(atX: run.frame.midX, y: run.frame.y + 2) == 0)
        #expect(graph.box(atX: members[1].midX, y: members[1].y + 2) == 2 && graph.run(atX: members[1].midX, y: members[1].y + 2) == nil)
        #expect(outline.maxX <= graph.width && outline.maxY <= graph.height)
    }

    @Test func whatIsARunAndWhatIsNot() throws {
        func cheap(_ name: String, _ children: [OperatorProfile]) -> OperatorProfile { OperatorProfile(name: name, seconds: 0.0001, rows: 5, children: children) }
        func trace(_ plan: OperatorProfile) -> ExecutionTrace { ExecutionTrace(kind: .run, operators: plan) }
        let leaf = Self.scan("big", rows: 1000, seconds: 1)
        // Two are a run, one is not; an operator at 1% or more ends a run.
        #expect(ProfileGraph(trace(cheap("PROJECTION", [cheap("FILTER", [cheap("PROJECTION", [leaf])])]))).runs.map(\.members) == [[1, 2]])
        #expect(ProfileGraph(trace(cheap("PROJECTION", [cheap("FILTER", [leaf])]))).runs.isEmpty)
        let split = cheap("PROJECTION", [cheap("FILTER", [cheap("PROJECTION", [
            OperatorProfile(name: "ORDER_BY", seconds: 0.05, rows: 5, children: [cheap("PROJECTION", [cheap("FILTER", [leaf])])]),
        ])])])
        #expect(ProfileGraph(trace(split)).runs.map(\.members) == [[1, 2], [4, 5]])
        // An operator with two inputs, and one with none, is never in a run; the runs are under the join, one in each column.
        let join = OperatorProfile(name: "HASH_JOIN", seconds: 0, rows: 5, children: [
            cheap("PROJECTION", [cheap("PROJECTION", [leaf])]), cheap("PROJECTION", [cheap("FILTER", [Self.scan("tiny", rows: 1, seconds: 0)])]),
        ])
        let joined = ProfileGraph(trace(cheap("PROJECTION", [join])))
        #expect(joined.runs.map(\.members) == [[2, 3], [5, 6]] && !joined.boxes[1].isHidden && !joined.boxes[7].isHidden)
        #expect(joined.runs[0].frame.maxX + ProfileGraph.Metrics().horizontalGap <= joined.runs[1].frame.x + 0.001)
        #expect(joined.runs.map(\.key) == [joined.boxes[2].key, joined.boxes[5].key])
        // Below a CTE at the root the result comes out of its last input: that one keeps its box, the root does too (it has two inputs).
        let cte = OperatorProfile(name: "CTE", seconds: 0, rows: 0, details: ["CTE Name": "paid"], children: [
            leaf, cheap("PROJECTION", [cheap("PROJECTION", [cheap("PROJECTION", [OperatorProfile(name: "CTE_SCAN", seconds: 0.5, rows: 5)])])]),
        ])
        let under = ProfileGraph(trace(cte))
        #expect(under.runs.map(\.members) == [[3, 4]] && !under.boxes[2].isHidden && under.boxes[2].run == nil)
        // A plan that was not run has no times, and no runs.
        let planned = ExecutionTrace(kind: .estimated, operators: OperatorProfile(name: "PROJECTION", seconds: 0, rows: 0, children: [
            OperatorProfile(name: "PROJECTION", seconds: 0, rows: 0, children: [OperatorProfile(name: "PROJECTION", seconds: 0, rows: 0, children: [OperatorProfile(name: "SEQ_SCAN", seconds: 0, rows: 0)])]),
        ]))
        #expect(ProfileGraph(planned).runs.isEmpty && ProfileGraph(planned).boxes.allSatisfy { !$0.isHidden })
    }
}
