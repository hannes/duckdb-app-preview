// How a result was made, as the Execution side of the results area shows it: the trace of a
// statement that was run, the trace of a live preview (which ran with a row limit), or the plan
// of a statement that was not run at all. And the operator tree as rows to draw.
//
// The tree keeps the plan's real structure, but a chain of operators with one input each is
// not indented further and further: it is a column of rows joined by a line, and only where an
// operator has two inputs (a join, a union) does the tree step to the right. A deep plan stays
// on the left of the screen.
import DuckDBEngine
import Foundation

public struct ExecutionTrace: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The statement was run in full.
        case run
        /// A live preview: the statement ran with a row limit on top.
        case preview(rowLimit: Int?)
        /// Nothing ran: DuckDB's plan with the rows the planner expects.
        case estimated
    }
    public var kind: Kind
    public var operators: OperatorProfile
    public var statistics: RunStatistics?

    public init(kind: Kind, operators: OperatorProfile, statistics: RunStatistics? = nil) {
        self.kind = kind
        // (Everything that is made of a plan goes down it level by level: a plan of very many levels is cut first.)
        self.operators = OperatorTree.limited(operators)
        self.statistics = statistics
    }

    /// The trace a result carries (`ResultHandle.profile`).
    public init(_ profile: ResultProfile) {
        self.init(kind: profile.isPreview ? .preview(rowLimit: profile.rowLimit) : .run, operators: profile.operators, statistics: profile.statistics)
    }

    public var isEstimated: Bool { kind == .estimated }

    /// A few words in front of the tree: what this is the plan of.
    public var title: String {
        switch kind {
        case .run: return "Execution of the run"
        case .preview: return "Plan of the capped preview"
        case .estimated: return "Estimated plan"
        }
    }

    /// The line beside the title: what the numbers are worth.
    public var caption: String {
        switch kind {
        case .run:
            var parts: [String] = []
            if let seconds = statistics?.seconds { parts.append(Words.elapsed(seconds)) }
            if let cpu = statistics?.cpuSeconds, cpu > 0 { parts.append("\(Words.elapsed(cpu)) of processor time") }
            if let rows = statistics?.rowsReturned { parts.append(Words.rows(rows) + " returned") }
            return parts.joined(separator: " · ")
        case .preview(let limit):
            let cap = limit.map { "the first \(Words.rows($0))" } ?? "the first rows"
            return "Ran for \(cap) only; a full run may be planned differently. ⌘↩ runs it in full."
        case .estimated:
            return "Not run. Row counts are what the planner expects; ⌘↩ runs the statement and shows times."
        }
    }
}

/// One operator as a row of the tree.
public struct OperatorRow: Equatable, Sendable {
    /// The child indexes from the root: what tells the same operator in the next trace.
    public var path: [Int]
    /// How far to the right the row stands. It grows only where an operator has several inputs.
    public var depth: Int
    /// The operator is the single input of the row above: a line joins the two at the same depth.
    public var continuesChain: Bool
    /// The operator is one of several inputs: it hangs from the line of its parent, one depth to the left.
    public var isBranch: Bool
    /// The last of its parent's inputs (the parent's line ends here).
    public var isLastBranch: Bool
    /// Depths at which the line of an operator further up passes this row on its way to a later input.
    public var guides: [Int]
    public var hasInputs: Bool

    public var name: String
    /// The few words that say what the operator works on: its table, the join's condition.
    public var summary: String
    /// Everything DuckDB says about it, for the part that opens: key and value, the known keys first.
    public var details: [OperatorDetail]

    public var seconds: Double
    /// Of the slowest operator's time (the length of the bar), 0...1.
    public var share: Double
    /// Of the time of all operators.
    public var fraction: Double
    /// One of the operators that took most of the time: marked.
    public var isSlow: Bool
    public var rows: Int
    public var rowsScanned: Int?
    public var estimatedRows: Int?
    /// "12× more than estimated", when the planner was off by a factor of ten or more.
    public var estimateNote: String?
}

public struct OperatorDetail: Equatable, Sendable {
    public var key: String
    public var value: String
}

public enum OperatorTree {
    /// The keys whose values say most about an operator, in the order they are shown.
    static let knownKeys = ["Table", "Function", "Join Type", "Conditions", "Filters", "Groups", "Aggregates", "Order By", "Projections"]

    /// The most levels of a plan that are shown and worked on: what is below is one operator of this name.
    public static let deepest = 400
    public static let moreName = "MORE_OPERATORS"

    /// The plan with at most `limit` levels: under an operator at the last level stands one that says how many are
    /// below it, with their time. Made without going down the plan by calls of itself: the depth of a plan (DuckDB
    /// makes none of thousands of levels, but what is read is whatever a file or a later version says) is never
    /// the depth of the stack.
    public static func limited(_ root: OperatorProfile, depth limit: Int = deepest) -> OperatorProfile {
        // The operators that stay, parents before their inputs and inputs in their order; what is below the
        // last level is counted for the operator there.
        var kept: [(node: OperatorProfile, parent: Int)] = []
        var hidden: [Int: (count: Int, seconds: Double)] = [:]
        var waiting: [(node: OperatorProfile, parent: Int, depth: Int)] = [(root, -1, 1)]
        while let (node, parent, depth) = waiting.popLast() {
            if depth > limit {
                let before = hidden[parent] ?? (0, 0)
                hidden[parent] = (before.count + 1, before.seconds + node.seconds)
                for child in node.children { waiting.append((child, parent, depth + 1)) }
                continue
            }
            let index = kept.count
            kept.append((node, parent))
            for child in node.children.reversed() { waiting.append((child, index, depth + 1)) }
        }
        guard !hidden.isEmpty else { return root }
        // Put together again from the last operator to the first.
        var inputs = [[OperatorProfile]](repeating: [], count: kept.count)
        var result = root
        for index in kept.indices.reversed() {
            var node = kept[index].node
            if let below = hidden[index] {
                node.children = [OperatorProfile(name: moreName, seconds: below.seconds, rows: node.children.first?.rows ?? 0,
                                                 details: ["Not shown": "\(Words.count(below.count)) operators below this one"])]
            } else {
                node.children = inputs[index].reversed()
            }
            inputs[index] = []
            if kept[index].parent >= 0 { inputs[kept[index].parent].append(node) } else { result = node }
        }
        return result
    }

    /// The rows of a trace, from the operator that produces the result down to the scans.
    public static func rows(of trace: ExecutionTrace) -> [OperatorRow] {
        var total = 0.0, slowest = 0.0
        func measure(_ node: OperatorProfile) {
            total += node.seconds
            slowest = max(slowest, node.seconds)
            node.children.forEach(measure)
        }
        measure(trace.operators)
        var rows: [OperatorRow] = []
        func visit(_ node: OperatorProfile, path: [Int], depth: Int, chain: Bool, branch: Bool, last: Bool, guides: [Int]) {
            let fraction = total > 0 ? node.seconds / total : 0
            var note: String?
            if !trace.isEstimated, let estimated = node.estimatedRows {
                // (Counted from one row up: "0 instead of 3" is no factor.)
                let actual = Double(max(node.rows, 1)), expected = Double(max(estimated, 1))
                if actual >= expected * 10 { note = "\(factor(actual / expected))× more than estimated" }
                if expected >= actual * 10 { note = "\(factor(expected / actual))× fewer than estimated" }
            }
            rows.append(OperatorRow(
                path: path, depth: depth, continuesChain: chain, isBranch: branch, isLastBranch: last, guides: guides, hasInputs: !node.children.isEmpty,
                name: node.name, summary: summary(of: node), details: details(of: node),
                seconds: node.seconds, share: slowest > 0 ? node.seconds / slowest : 0, fraction: fraction,
                // The slowest, and whatever else took a quarter of the time (when times mean something at all).
                isSlow: !trace.isEstimated && node.seconds > 0 && total > 0 && (node.seconds == slowest || fraction >= 0.25) && fraction >= 0.1,
                rows: node.rows, rowsScanned: node.rowsScanned, estimatedRows: node.estimatedRows, estimateNote: note))
            if node.children.count == 1 {
                visit(node.children[0], path: path + [0], depth: depth, chain: true, branch: false, last: false, guides: guides)
            } else {
                for (index, child) in node.children.enumerated() {
                    let isLast = index == node.children.count - 1
                    // Under an input that is not the last, the parent's line goes on past its rows.
                    visit(child, path: path + [index], depth: depth + 1, chain: false, branch: true, last: isLast, guides: isLast ? guides : guides + [depth])
                }
            }
        }
        visit(trace.operators, path: [], depth: 0, chain: false, branch: false, last: false, guides: [])
        // A row under a branch that is not the last has the parent's line as a guide; the
        // branch row itself draws its own elbow instead.
        for index in rows.indices where rows[index].isBranch {
            let own = rows[index].depth - 1
            rows[index].guides.removeAll { $0 == own }
        }
        return rows
    }

    private static func factor(_ value: Double) -> String {
        value >= 1000 ? Words.compact(Int(value)) : String(Int(value.rounded()))
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// What stands beside the operator's name: the first known things DuckDB says about it.
    public static func summary(of node: OperatorProfile) -> String {
        var parts: [String] = []
        for key in ["Table", "Function", "Join Type", "Conditions", "Filters", "Groups", "Order By"] {
            guard let value = node.details[key], !value.isEmpty else { continue }
            parts.append(key == "Join Type" ? oneLine(value).lowercased() : oneLine(value))
            if parts.count == 2 { break }
        }
        if parts.isEmpty, let info = node.details["info"] { parts.append(oneLine(info)) }
        return parts.joined(separator: " · ")
    }

    public static func details(of node: OperatorProfile) -> [OperatorDetail] {
        let known = knownKeys.compactMap { key in node.details[key].map { OperatorDetail(key: key, value: oneLine($0)) } }
        let rest = node.details.keys.filter { !knownKeys.contains($0) }.sorted().compactMap { key in node.details[key].map { OperatorDetail(key: key == "info" ? "Info" : key, value: oneLine($0)) } }
        var all = (known + rest).filter { !$0.value.isEmpty }
        if let bytes = node.bytes, bytes > 0 { all.append(OperatorDetail(key: "Result size", value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))) }
        return all
    }

    /// The tree as text, for the pasteboard: one operator per line with its numbers, inputs
    /// indented as the tree is drawn, details under each.
    public static func text(of trace: ExecutionTrace) -> String {
        var lines = [trace.title + (trace.caption.isEmpty ? "" : ": " + trace.caption), ""]
        for row in rows(of: trace) {
            let indent = String(repeating: "  ", count: row.depth)
            var numbers: [String] = []
            if !trace.isEstimated {
                numbers.append(Words.elapsed(row.seconds) + " (" + Words.percent(row.fraction) + ")")
                numbers.append(Words.rows(row.rows))
                if let scanned = row.rowsScanned, scanned != row.rows { numbers.append("\(Words.count(scanned)) scanned") }
            }
            if let estimated = row.estimatedRows { numbers.append("estimated \(Words.rows(estimated))") }
            lines.append(indent + (row.isBranch ? "└ " : row.continuesChain ? "↑ " : "") + row.name + (numbers.isEmpty ? "" : "  " + numbers.joined(separator: ", ")))
            for detail in row.details { lines.append(indent + "    " + detail.key + ": " + detail.value) }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
