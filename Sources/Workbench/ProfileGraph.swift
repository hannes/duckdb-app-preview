// The execution of a statement as a picture: the operators as boxes in a tree (the operator
// that produces the result on top, its inputs below it, joined by lines), every box coloured
// by its share of the time, a few figures of the statement as a whole in front, and the
// operators once more as a list with the slowest first.
//
// The design follows the two views DuckDB itself has of a profile: the page that
// `python -m duckdb.query_graph` writes (figures, a table of where the time went, a tree of
// boxes shaded by time) and the page behind `EXPLAIN (ANALYZE, FORMAT HTML)` (cards with a
// stripe in the colour of the operator's kind, rows and time, a bar for the share of time,
// a tint from 1%, 10% and 25% of the time on, details that open on a click, lines whose
// width follows the rows that flow through them). Nothing of those pages is used: this file
// is the arithmetic (what stands in a box, how large it is and where, the colours' steps, the
// ranking), in plain values, and `ExecutionViewController` draws them.
import DuckDBEngine
import Foundation

/// What an operator does, coarsely: the colour of its stripe. The classes and their order of
/// testing are those of DuckDB's own renderers.
public enum OperatorKind: String, CaseIterable, Sendable {
    case scan, join, aggregate, window, filter, order, union, cte, projection, other

    public init(name: String, isLeaf: Bool, details: [String: String]) {
        let name = name.uppercased()
        // CTE first: CTE_SCAN has SCAN in its name and belongs here.
        if name.contains("CTE") { self = .cte }
        else if name.contains("SCAN") || name.contains("GET") { self = .scan }
        else if name.contains("JOIN") || name == "CROSS_PRODUCT" { self = .join }
        else if name.contains("WINDOW") { self = .window }
        else if name.contains("AGGREGATE") || name.contains("GROUP_BY") || name.contains("DISTINCT") { self = .aggregate }
        else if name.contains("ORDER_BY") || name.contains("TOP_N") { self = .order }
        else if name.contains("PROJECTION") { self = .projection }
        else if name.contains("UNION") { self = .union }
        else if name.contains("FILTER") { self = .filter }
        else if isLeaf, details["Table"] != nil || details["Function"] != nil { self = .scan }
        else { self = .other }
    }

    public var label: String {
        switch self {
        case .scan: return "Scan"
        case .join: return "Join"
        case .aggregate: return "Aggregate"
        case .window: return "Window"
        case .filter: return "Filter"
        case .order: return "Order"
        case .union: return "Union"
        case .cte: return "CTE"
        case .projection: return "Projection"
        case .other: return "Other"
        }
    }

    /// The colour of the kind as 0xRRGGBB: saturated mid tones that stand on a light and on a
    /// dark background alike (those of DuckDB's page).
    public var rgb: UInt32 {
        switch self {
        case .scan: return 0x00c770
        case .join: return 0x7d66ff
        case .aggregate: return 0x2eafff
        case .window: return 0xe93d82
        case .filter: return 0x06b6d4
        case .order: return 0xff8733
        case .union: return 0x12a594
        case .cte: return 0xbf7d3a
        case .projection: return 0x808080
        case .other: return 0xb0b0b0
        }
    }
}

/// How much of the statement's time an operator took, in the steps at which its box changes colour.
public enum ProfileHeat: Int, Comparable, Sendable {
    /// Under 1%: no colour.
    case none
    /// From 1%.
    case moderate
    /// From 10%.
    case high
    /// A quarter of the time or more.
    case critical

    public init(fraction: Double) {
        if !fraction.isFinite || fraction < 0.01 { self = .none }
        else if fraction < 0.10 { self = .moderate }
        else if fraction < 0.25 { self = .high }
        else { self = .critical }
    }

    public static func < (a: ProfileHeat, b: ProfileHeat) -> Bool { a.rawValue < b.rawValue }

    public var words: String {
        switch self {
        case .none: return "under 1% of the time"
        case .moderate: return "1% of the time or more"
        case .high: return "10% of the time or more"
        case .critical: return "a quarter of the time or more"
        }
    }
}

/// One figure of the statement as a whole: "Total time", "38 ms".
public struct ProfileFigure: Equatable, Sendable {
    public var label: String
    public var value: String
    /// The same in a sentence, for the tooltip.
    public var detail: String
}

public struct ProfileRect: Equatable, Sendable {
    public var x, y, width, height: Double
    public var midX: Double { x + width / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public func intersects(_ other: ProfileRect) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }
}

/// One operator as a box.
public struct ProfileBox: Equatable, Sendable {
    public struct Metric: Equatable, Sendable {
        public enum Role: Sendable { case rows, time, scanned, estimate }
        public var role: Role
        /// "ROWS", "TIME", "SCANNED", "EST."
        public var label: String
        /// Short: "59.4M", "114 ms".
        public var value: String
        /// In full, for the tooltip: "59,400,423 rows".
        public var full: String
        /// Where the column starts from the box's left edge, and how wide it is.
        public var x, width: Double
    }

    /// What stands in the box from top to bottom. `y` is from the box's top.
    public struct Part: Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            /// The title, and under it the operator's name when the title is its table.
            case heading
            case metrics
            /// The share of time as a bar with the percentage beside it.
            case bar
            /// "12× more than estimated".
            case note(String)
            /// From here down the box is the operator's details.
            case separator
            /// Closed: one detail on one line, cut where the box ends.
            case summary(key: String, value: String)
            /// Open: the name of a detail, then its lines.
            case detailKey(String)
            case detailLine(String)
        }
        public var content: Content
        public var y, height: Double
    }

    /// The child indexes from the root; the same as `OperatorRow.path`.
    public var path: [Int]
    /// Tells the same operator in the next trace: path and name.
    public var key: String
    /// DuckDB's name: "HASH_JOIN".
    public var name: String
    /// What the box is called: the table or function of a scan, else the operator ("Hash Join").
    public var title: String
    /// The operator under a title that is a table: "Table Scan".
    public var subtitle: String?
    public var kind: OperatorKind
    public var seconds: Double
    /// Of the time of all operators, 0...1.
    public var fraction: Double
    public var heat: ProfileHeat
    public var metrics: [Metric]
    public var parts: [Part]
    public var hasDetails: Bool
    public var isOpen: Bool
    public var frame: ProfileRect
    /// The index of the box above; `nil` for the root.
    public var parent: Int?
    public var children: [Int]
    /// The run of cheap operators the box belongs to (index into `ProfileGraph.runs`).
    public var run: Int?
    /// The box is in a run that is closed: it is not drawn (the run's one node stands for it)
    /// and its frame is the run's.
    public var isHidden: Bool
    /// Everything about the operator as text, uncut: for the tooltip.
    public var description: String
}

/// The line from a box down to one of its inputs: a curve that leaves the upper box straight
/// down and enters the lower one straight from above.
public struct ProfileEdge: Equatable, Sendable {
    public var from, to: Int
    public var startX, startY, endX, endY: Double
    /// How far the curve's control points are below the start and above the end.
    public var bend: Double
    /// By the rows that flow through: the widest line carries the most rows.
    public var width: Double
}

/// A run of operators that follow one another, each with one input and each under 1% of the
/// statement's time: the projections and the like that plans are full of. Closed, the run is
/// one small node ("4 operators · 0.3 ms"); opened by a click, its operators are boxes like
/// any other under a header that closes it again.
public struct ProfileRun: Equatable, Sendable {
    /// Indexes into `ProfileGraph.boxes`, from the top of the run down. Two or more.
    public var members: [Int]
    /// Tells the same run in the next trace: the key of its first operator.
    public var key: String
    public var isOpen: Bool
    public var seconds: Double
    /// Of the time of all operators.
    public var fraction: Double
    /// The kinds of the members in their order, for a dot each.
    public var kinds: [OperatorKind]
    /// "4 operators".
    public var title: String
    /// Closed: the node. Open: the header above the first member.
    public var frame: ProfileRect
    /// Open: around the header and the members; `nil` when closed.
    public var outline: ProfileRect?
    /// The members with their times, for the tooltip.
    public var description: String
}

/// One operator in the list of where the time went.
public struct ProfileRank: Equatable, Sendable {
    /// Index into `ProfileGraph.boxes`.
    public var box: Int
    public var title: String
    public var subtitle: String?
    public var kind: OperatorKind
    public var seconds: Double
    public var fraction: Double
    /// Of the slowest operator's time: the length of the row's bar.
    public var share: Double
    public var heat: ProfileHeat
    public var rows: Int
}

/// The time of all operators of one kind.
public struct ProfileKindShare: Equatable, Sendable {
    public var kind: OperatorKind
    public var count: Int
    public var seconds: Double
    public var fraction: Double
}

public struct ProfileGraph: Equatable, Sendable {
    /// The measures of a box. The view draws by the same numbers.
    public struct Metrics: Equatable, Sendable {
        public var boxWidth = 248.0
        /// Between two boxes side by side, and from a box down to its inputs.
        public var horizontalGap = 28.0
        public var verticalGap = 32.0
        /// Around the whole tree.
        public var margin = 24.0
        /// Left of the text (the stripe is in it) and right of it.
        public var leading = 14.0
        public var trailing = 12.0
        public var top = 8.0
        public var bottom = 8.0
        public var titleHeight = 17.0
        public var subtitleHeight = 14.0
        public var metricsHeight = 30.0
        public var barHeight = 12.0
        public var noteHeight = 15.0
        public var separatorHeight = 9.0
        /// A closed run of cheap operators, the header of an open one, and the header's distance from the first of its boxes.
        public var runHeight = 34.0
        public var runHeaderHeight = 24.0
        public var runHeaderGap = 10.0
        /// How far the outline of an open run is outside its boxes.
        public var runOutset = 7.0
        public var summaryHeight = 15.0
        public var detailKeyHeight = 15.0
        public var detailLineHeight = 14.0
        /// Characters of the monospaced font of the details that fit beside each other in a box.
        public var charactersPerLine = 34
        /// Details shown while the box is closed (of `summaryKeys`; the others show when it is opened).
        public var summaryLines = 2
        /// Lines of one detail in an open box; what is beyond is in the tooltip and the copied text.
        public var linesPerDetail = 24
        public init() {}
    }

    public var isEstimated: Bool
    /// False for a plan that was not run and for a statement whose operators report no time:
    /// then there are no colours, no bars and no ranking.
    public var isTimed: Bool
    public var boxes: [ProfileBox]
    /// The runs of cheap operators; a box says which one it is in.
    public var runs: [ProfileRun]
    public var edges: [ProfileEdge]
    public var width, height: Double
    /// The operators that took time, the slowest first; empty when not timed.
    public var ranking: [ProfileRank]
    /// The kinds that occur with their share of the time, in the order of `OperatorKind`.
    public var kinds: [ProfileKindShare]
    public var figures: [ProfileFigure]
    /// What the numbers are worth, for a preview and a plan that was not run; `nil` for a run.
    public var notice: String?

    /// `open`: the keys of the boxes whose details are open. `openRuns`: the keys of the runs that are opened into their boxes.
    public init(_ trace: ExecutionTrace, open: Set<String> = [], openRuns: Set<String> = [], metrics m: Metrics = Metrics()) {
        let rows = OperatorTree.rows(of: trace)
        isEstimated = trace.isEstimated
        var nodes: [OperatorProfile] = []
        var parents: [Int?] = []
        var childLists: [[Int]] = []
        func walk(_ node: OperatorProfile, parent: Int?) {
            let index = nodes.count
            nodes.append(node)
            parents.append(parent)
            childLists.append([])
            if let parent { childLists[parent].append(index) }
            for child in node.children { walk(child, parent: index) }
        }
        walk(trace.operators, parent: nil)
        let total = nodes.reduce(0) { $0 + $1.seconds }
        let timed = !trace.isEstimated && total > 0
        isTimed = timed

        // The boxes, each with what stands in it; their places come after.
        var boxes: [ProfileBox] = []
        for (index, node) in nodes.enumerated() {
            let row = rows[index]
            let source = ProfileGraph.source(of: node)
            let pretty = ProfileGraph.prettyName(node.name)
            let key = row.path.map(String.init).joined(separator: ".") + "/" + row.name
            let sections = ProfileGraph.sections(of: node, titled: source != nil)
            let isOpen = open.contains(key) && !sections.isEmpty

            var columns: [ProfileBox.Metric] = []
            func add(_ role: ProfileBox.Metric.Role, _ label: String, _ value: String, _ full: String, width: Double) {
                columns.append(.init(role: role, label: label, value: value, full: full, x: 0, width: width))
            }
            if !trace.isEstimated {
                add(.rows, "ROWS", Words.compact(node.rows), Words.rows(node.rows), width: 52)
                add(.time, "TIME", Words.elapsed(node.seconds), Words.elapsed(node.seconds) + (timed ? ", " + Words.percent(row.fraction) + " of the time of all operators" : ""), width: 66)
                if let scanned = node.rowsScanned, scanned != node.rows {
                    add(.scanned, "SCANNED", Words.compact(scanned), Words.rows(scanned) + " read before filtering", width: 54)
                }
                if let estimated = node.estimatedRows {
                    add(.estimate, "EST.", Words.compact(estimated), "The planner expected " + Words.rows(estimated), width: 50)
                }
            } else if let estimated = node.estimatedRows {
                add(.estimate, "EST. ROWS", Words.compact(estimated), "The planner expects " + Words.rows(estimated), width: 80)
            }
            var x = m.leading
            for column in columns.indices { columns[column].x = x; x += columns[column].width }

            var parts: [ProfileBox.Part] = []
            var y = m.top
            func part(_ content: ProfileBox.Part.Content, _ height: Double) {
                parts.append(.init(content: content, y: y, height: height))
                y += height
            }
            // An operator that took under 1% of the time is a small box while it is closed: its
            // name and numbers. Plans are full of them, and the eye is to go to the others.
            let isSlim = timed && !isOpen && ProfileHeat(fraction: row.fraction) == .none
            let summary = sections.filter { ProfileGraph.summaryKeys.contains($0.key) }.prefix(m.summaryLines)
            part(.heading, m.titleHeight + (source != nil ? m.subtitleHeight : 0) + 3)
            if !columns.isEmpty { part(.metrics, m.metricsHeight) }
            if timed, !isSlim { part(.bar, m.barHeight) }
            if let note = row.estimateNote, !isSlim { part(.note(note), m.noteHeight) }
            if isOpen || (!isSlim && !summary.isEmpty) {
                part(.separator, m.separatorHeight)
                if isOpen {
                    for section in sections {
                        part(.detailKey(section.key), m.detailKeyHeight)
                        var lines = section.values.flatMap { ProfileGraph.wrap($0, width: m.charactersPerLine) }
                        if lines.count > m.linesPerDetail {
                            lines = Array(lines.prefix(m.linesPerDetail - 1)) + ["… \(Words.count(lines.count - m.linesPerDetail + 1)) more lines"]
                        }
                        for line in lines { part(.detailLine(line), m.detailLineHeight) }
                        y += 3
                    }
                } else {
                    for section in summary {
                        part(.summary(key: section.key, value: section.values.joined(separator: " · ")), m.summaryHeight)
                    }
                }
            }
            let height = y + m.bottom

            var description = [node.name + (source.map { " " + $0 } ?? "")]
            if !trace.isEstimated {
                description.append(Words.elapsed(node.seconds) + (timed ? " (" + Words.percent(row.fraction) + ")" : "") + ", " + Words.rows(node.rows)
                                   + (node.rowsScanned.map { $0 != node.rows ? ", \(Words.count($0)) scanned" : "" } ?? ""))
            }
            if let estimated = node.estimatedRows { description.append("Estimated: " + Words.rows(estimated) + (row.estimateNote.map { " (" + $0 + ")" } ?? "")) }
            for detail in OperatorTree.details(of: node) { description.append(detail.key + ": " + detail.value) }

            boxes.append(ProfileBox(
                path: row.path, key: key, name: node.name, title: source ?? pretty, subtitle: source != nil ? pretty : nil,
                kind: OperatorKind(name: node.name, isLeaf: node.children.isEmpty, details: node.details),
                seconds: node.seconds, fraction: timed ? row.fraction : 0, heat: timed ? ProfileHeat(fraction: row.fraction) : .none,
                metrics: columns, parts: parts, hasDetails: !sections.isEmpty, isOpen: isOpen,
                frame: ProfileRect(x: 0, y: 0, width: m.boxWidth, height: height),
                parent: parents[index], children: childLists[index], run: nil, isHidden: false, description: description.joined(separator: "\n")))
        }

        // The runs: operators that follow one another, each with one input and under 1% of
        // the time. The operator the result comes out of keeps its box (its rows are the
        // statement's rows), so a run starts below it.
        let resultOperator = ProfileGraph.resultIndex(nodes: nodes, children: childLists)
        func isCheap(_ index: Int) -> Bool {
            timed && index != resultOperator && boxes[index].children.count == 1 && ProfileHeat(fraction: boxes[index].fraction) == .none
        }
        var runs: [ProfileRun] = []
        var index = 0
        while index < boxes.count {
            var members: [Int] = []
            var next = index
            while isCheap(next) { members.append(next); next = boxes[next].children[0] }
            guard members.count >= 2 else { index += 1; continue }
            let seconds = members.reduce(0) { $0 + boxes[$1].seconds }
            let key = boxes[members[0]].key
            let lines = members.map { boxes[$0].title + "  " + Words.elapsed(boxes[$0].seconds) }
            runs.append(ProfileRun(members: members, key: key, isOpen: openRuns.contains(key), seconds: seconds, fraction: total > 0 ? seconds / total : 0,
                                   kinds: members.map { boxes[$0].kind }, title: "\(members.count) operators",
                                   frame: ProfileRect(x: 0, y: 0, width: m.boxWidth, height: 0), outline: nil,
                                   description: (["\(members.count) operators, together \(Words.elapsed(seconds)) (\(Words.percent(total > 0 ? seconds / total : 0)) of the time)"] + lines).joined(separator: "\n")))
            for member in members { boxes[member].run = runs.count - 1 }
            // (The members follow one another in the order of the boxes: the next candidate is behind the last.)
            index = members[members.count - 1] + 1
        }

        // The places: an operator stands in the middle above its inputs, which stand side by
        // side under its lower edge; a single input straight below. What is placed is a unit:
        // a box, or a closed run (one node for all its members, whose inputs are those of
        // its last member), or the first box of an open run with the run's header on top.
        var unitChildren = boxes.map(\.children)
        var unitParent = boxes.map(\.parent)
        var bodyHeight = boxes.map(\.frame.height)
        var headRoom = [Double](repeating: 0, count: boxes.count)
        for run in runs {
            let first = run.members[0], last = run.members[run.members.count - 1]
            if run.isOpen {
                headRoom[first] = m.runHeaderHeight + m.runHeaderGap
            } else {
                for member in run.members { boxes[member].isHidden = true }
                unitChildren[first] = boxes[last].children
                for child in boxes[last].children { unitParent[child] = first }
                bodyHeight[first] = m.runHeight
            }
        }
        // (A unit is named by its box, or by the first member of its closed run.)
        func isUnit(_ index: Int) -> Bool { !boxes[index].isHidden || boxes[index].run.map { runs[$0].members[0] == index } ?? false }
        let units = boxes.indices.filter(isUnit)
        // Widths from the leaves up (the boxes are in the order parent before child, so backwards is leaves first).
        var spans = [Double](repeating: m.boxWidth, count: boxes.count)
        for unit in units.reversed() where !unitChildren[unit].isEmpty {
            let children = unitChildren[unit]
            spans[unit] = max(m.boxWidth, children.reduce(0) { $0 + spans[$1] } + Double(children.count - 1) * m.horizontalGap)
        }
        var lefts = [Double](repeating: m.margin, count: boxes.count)
        var tops = [Double](repeating: m.margin, count: boxes.count)
        var bottoms = [Double](repeating: 0, count: boxes.count)
        var xs = [Double](repeating: 0, count: boxes.count)
        for unit in units {
            let children = unitChildren[unit]
            tops[unit] = unitParent[unit].map { bottoms[$0] + m.verticalGap } ?? m.margin
            bottoms[unit] = tops[unit] + headRoom[unit] + bodyHeight[unit]
            let inner = children.reduce(0) { $0 + spans[$1] } + Double(max(children.count - 1, 0)) * m.horizontalGap
            var x = lefts[unit] + (spans[unit] - inner) / 2
            for child in children { lefts[child] = x; x += spans[child] + m.horizontalGap }
        }
        for unit in units.reversed() {
            let children = unitChildren[unit]
            if let first = children.first, let last = children.last {
                xs[unit] = (xs[first] + xs[last]) / 2
            } else {
                xs[unit] = lefts[unit] + (spans[unit] - m.boxWidth) / 2
            }
        }
        for unit in units {
            boxes[unit].frame.x = xs[unit]
            boxes[unit].frame.y = tops[unit] + headRoom[unit]
        }
        for index in runs.indices {
            let first = runs[index].members[0], last = runs[index].members[runs[index].members.count - 1]
            if runs[index].isOpen {
                runs[index].frame = ProfileRect(x: xs[first], y: tops[first], width: m.boxWidth, height: m.runHeaderHeight)
                runs[index].outline = ProfileRect(x: xs[first] - m.runOutset, y: tops[first] - m.runOutset, width: m.boxWidth + 2 * m.runOutset,
                                                  height: bottoms[last] - tops[first] + 2 * m.runOutset)
            } else {
                runs[index].frame = ProfileRect(x: xs[first], y: tops[first], width: m.boxWidth, height: m.runHeight)
                for member in runs[index].members { boxes[member].frame = runs[index].frame }
            }
        }
        width = (units.map { xs[$0] + m.boxWidth }.max() ?? 0) + m.margin
        height = (units.map { bottoms[$0] }.max() ?? 0) + m.margin

        // The lines: as wide as the rows that come up through them are many. A line ends on
        // top of what stands there: a box, a closed run, the header of an open one.
        func flow(_ node: OperatorProfile) -> Int { trace.isEstimated ? node.estimatedRows ?? 0 : node.rows }
        let most = nodes.map(flow).max() ?? 0
        edges = units.compactMap { unit in
            guard let parent = unitParent[unit] else { return nil }
            let startX = xs[parent] + m.boxWidth / 2, endX = xs[unit] + m.boxWidth / 2
            return ProfileEdge(from: parent, to: unit, startX: startX, startY: bottoms[parent], endX: endX, endY: tops[unit],
                               bend: max(12, (tops[unit] - bottoms[parent]) / 2), width: ProfileGraph.edgeWidth(rows: flow(nodes[unit]), most: most))
        }
        self.runs = runs
        self.boxes = boxes

        let slowest = nodes.map(\.seconds).max() ?? 0
        ranking = !timed ? [] : boxes.indices
            .sorted { nodes[$0].seconds != nodes[$1].seconds ? nodes[$0].seconds > nodes[$1].seconds : $0 < $1 }
            .map { ProfileRank(box: $0, title: boxes[$0].title, subtitle: boxes[$0].subtitle, kind: boxes[$0].kind, seconds: nodes[$0].seconds,
                               fraction: boxes[$0].fraction, share: slowest > 0 ? nodes[$0].seconds / slowest : 0, heat: boxes[$0].heat, rows: nodes[$0].rows) }
        kinds = OperatorKind.allCases.compactMap { kind in
            let members = boxes.filter { $0.kind == kind }
            guard !members.isEmpty else { return nil }
            let seconds = members.reduce(0) { $0 + $1.seconds }
            return ProfileKindShare(kind: kind, count: members.count, seconds: seconds, fraction: timed ? seconds / total : 0)
        }
        figures = ProfileGraph.figures(of: trace, nodes: nodes)
        notice = trace.kind == .run ? nil : trace.caption
    }

    /// The box at a point of the picture.
    public func box(atX x: Double, y: Double) -> Int? {
        boxes.firstIndex { !$0.isHidden && $0.frame.x <= x && x < $0.frame.maxX && $0.frame.y <= y && y < $0.frame.maxY }
    }

    /// The run whose node (closed) or header (open) is at a point of the picture.
    public func run(atX x: Double, y: Double) -> Int? {
        runs.firstIndex { $0.frame.x <= x && x < $0.frame.maxX && $0.frame.y <= y && y < $0.frame.maxY }
    }

    /// The operator the statement's rows come out of: the root, or below a CTE at the root its last input.
    static func resultIndex(nodes: [OperatorProfile], children: [[Int]]) -> Int {
        var index = 0
        while nodes[index].name == "CTE", let last = children[index].last { index = last }
        return index
    }

    // MARK: the pieces

    /// 1.5 to 6.5 points, with the square root of the rows: a line with a hundredth of the rows is still seen.
    public static func edgeWidth(rows: Int, most: Int) -> Double {
        guard most > 0 else { return 1.5 }
        return 1.5 + (Double(max(rows, 0)) / Double(most)).squareRoot() * 5
    }

    /// "HASH_GROUP_BY" as "Hash Group By".
    public static func prettyName(_ name: String) -> String {
        let words = name.split(separator: "_").map { word -> String in
            let lower = word.lowercased()
            if ["cte", "ie", "asof"].contains(lower) { return lower == "asof" ? "AsOf" : lower.uppercased() }
            return lower.prefix(1).uppercased() + lower.dropFirst()
        }
        return words.isEmpty ? "Operator" : words.joined(separator: " ")
    }

    /// What a scan reads, as the box's title: the table without its database and schema
    /// ("memory.main.trips" is "trips"), the function, the name of a CTE.
    public static func source(of node: OperatorProfile) -> String? {
        if let table = node.details["Table"].map(OperatorTree.oneLine), !table.isEmpty {
            // The last part of the name; a dot inside double quotes is part of a name.
            var parts: [String] = [""]
            var quoted = false
            for character in table {
                if character == "\"" { quoted.toggle() }
                if character == ".", !quoted { parts.append("") } else { parts[parts.count - 1].append(character) }
            }
            return parts.last.flatMap { $0.isEmpty ? nil : $0 } ?? table
        }
        for key in ["Function", "CTE Name"] {
            if let value = node.details[key].map(OperatorTree.oneLine), !value.isEmpty { return value }
        }
        return nil
    }

    /// What says most about an operator, the most telling first: the lines of a closed box.
    static let summaryKeys = ["Join Type", "Conditions", "Filters", "Groups", "Aggregates", "Order By", "Function", "Projections", "Table"]

    /// The details of an operator as its box shows them: the known ones first, each with its
    /// lines as DuckDB wrote them. The table is left out when it is the box's title already
    /// and has nothing more to say (no database or schema in front).
    static func sections(of node: OperatorProfile, titled: Bool) -> [(key: String, values: [String])] {
        func lines(_ text: String) -> [String] {
            text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let first = summaryKeys
        var result: [(key: String, values: [String])] = []
        for key in first {
            guard let value = node.details[key] else { continue }
            let values = lines(value)
            if values.isEmpty { continue }
            if key == "Table", titled, values.count == 1, values[0] == source(of: node) { continue }
            if key == "Function", titled, node.details["Table"] == nil { continue }
            result.append((key, values))
        }
        for key in node.details.keys.filter({ !first.contains($0) }).sorted() {
            let values = lines(node.details[key] ?? "")
            if key == "CTE Name", titled, values.count == 1, values[0] == source(of: node) { continue }
            if !values.isEmpty { result.append((key == "info" ? "Info" : key, values)) }
        }
        if let bytes = node.bytes, bytes > 0 { result.append(("Result size", [Words.bytes(bytes)])) }
        return result
    }

    /// A text in lines of at most `width` characters, broken after a space or a comma where
    /// there is one in the later half of the line.
    public static func wrap(_ text: String, width: Int) -> [String] {
        let width = max(width, 4)
        var rest = Array(text)
        var lines: [String] = []
        while rest.count > width {
            var cut = width
            for index in stride(from: width, to: width / 2, by: -1) where rest[index - 1] == " " || rest[index - 1] == "," {
                cut = index
                break
            }
            lines.append(String(rest[..<cut]).trimmingCharacters(in: .whitespaces))
            rest.removeFirst(cut)
            while rest.first == " " { rest.removeFirst() }
        }
        if !rest.isEmpty || lines.isEmpty { lines.append(String(rest)) }
        return lines
    }

    /// The figures in front of the tree, in the order DuckDB's pages have them; only those
    /// that are known and say something (no "0 bytes read").
    static func figures(of trace: ExecutionTrace, nodes: [OperatorProfile]) -> [ProfileFigure] {
        guard !trace.isEstimated else {
            return [ProfileFigure(label: "Operators", value: Words.count(nodes.count), detail: "The plan has \(nodes.count == 1 ? "1 operator" : Words.count(nodes.count) + " operators")")]
        }
        let statistics = trace.statistics
        // (A figure that is no whole number, "inf", "nan", a count beyond the largest, is one that is not known.)
        func number(_ name: String) -> Int? { statistics?.metrics[name].flatMap { Double($0) }.flatMap { Int(exactly: $0.rounded()) } }
        var figures: [ProfileFigure] = []
        if let seconds = statistics?.seconds { figures.append(.init(label: "Total time", value: Words.elapsed(seconds), detail: "\(Words.elapsed(seconds)) from start to end, as DuckDB measured it")) }
        let operatorTime = nodes.reduce(0) { $0 + $1.seconds }
        if let cpu = statistics?.cpuSeconds ?? (operatorTime > 0 ? operatorTime : nil), cpu > 0 {
            figures.append(.init(label: "CPU time", value: Words.elapsed(cpu), detail: "\(Words.elapsed(cpu)) of processor time, summed over all threads"))
        }
        // What the statement returned: DuckDB's count, or (where it has none, as for a statement
        // whose plan begins with a CTE) the rows of the operator the result comes out of.
        var result = trace.operators
        while result.name == "CTE", let last = result.children.last { result = last }
        // (The same operator as `resultIndex`.)
        // (A UNION is given no count of its own by DuckDB: what its inputs gave together.)
        let produced = result.name == "UNION" && result.rows == 0 ? result.children.reduce(0) { $0 + $1.rows } : result.rows
        let returned = statistics?.rowsReturned.flatMap { $0 > 0 ? $0 : nil } ?? produced
        do { figures.append(.init(label: "Result rows", value: Words.count(returned), detail: Words.rows(returned) + " returned")) }
        let scans = nodes.compactMap(\.rowsScanned)
        if let scanned = number("total_rows_scanned") ?? (scans.isEmpty ? nil : scans.reduce(0, +)), scanned > 0 {
            figures.append(.init(label: "Rows scanned", value: Words.count(scanned), detail: Words.rows(scanned) + " read from tables and files"))
        }
        if let memory = number("peak_buffer_memory") ?? number("system_peak_buffer_memory"), memory > 0 {
            figures.append(.init(label: "Peak memory", value: Words.bytes(memory), detail: "At most \(Words.bytes(memory)) of memory in use"))
        }
        if let read = number("total_bytes_read"), read > 0 { figures.append(.init(label: "Data read", value: Words.bytes(read), detail: "\(Words.bytes(read)) read from files")) }
        if let written = number("total_bytes_written"), written > 0 { figures.append(.init(label: "Data written", value: Words.bytes(written), detail: "\(Words.bytes(written)) written to files")) }
        return figures
    }
}
