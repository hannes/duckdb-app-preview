// DuckDB's own parse of a statement, as a tree with places in the text: for the editor to
// read structure from where the statement parses, in place of working it out from tokens.
import Foundation

/// A node of DuckDB's parse tree (`json_serialize_sql`), as DuckDB names things.
///
/// Places in the text: DuckDB gives a start and a length for expressions (column references,
/// constants, comparisons, function calls, subqueries, casts, CASE, ...) and for the tables of
/// a FROM clause (a table's name, a join from its JOIN keyword, a subquery with its
/// parentheses). It gives a start without a length for operators written between their
/// operands (`a + 1`: the place of the `+`), and nothing at all for a SELECT as a whole, a
/// set operation, the entries of WITH, ORDER BY and LIMIT, and aliases. For those the range
/// is worked out: from the node's children, and for queries from the tokens around them
/// (`isRangeExact` is false). Only queries have a tree: DuckDB serialises nothing else.
public struct SyntaxNode: Sendable, Equatable {
    /// DuckDB's `type`: "SELECT_NODE", "SET_OPERATION_NODE", "COLUMN_REF", "FUNCTION",
    /// "BASE_TABLE", "JOIN", "SUBQUERY", "VALUE_CONSTANT", "COMPARE_EQUAL", "ORDER_MODIFIER", ...;
    /// "CTE" for an entry of a WITH clause.
    public var kind: String
    /// DuckDB's `class` for expressions ("COLUMN_REF", "FUNCTION", "COMPARISON", "CONSTANT",
    /// "SUBQUERY", "CAST", "CASE", "OPERATOR", "CONJUNCTION", "WINDOW", "STAR", ...); `nil` for the rest.
    public var expressionClass: String?
    /// What the node is to its parent, as DuckDB names the field: "select_list", "from_table",
    /// "where_clause", "group_expressions", "having", "qualify", "left", "right", "condition",
    /// "children", "child", "subquery", "expression", "cte", ...
    public var role: String
    /// Where the node is in the statement that was passed in (UTF-16), when known.
    public var range: UTF16Range?
    /// True when DuckDB gave start and length; false when the range was worked out.
    public var isRangeExact: Bool
    /// The node's own fields that are plain values, as text: "alias", "table_name",
    /// "schema_name", "catalog_name", "function_name", "column_names" (joined with dots),
    /// "join_type", "setop_type", "name" (of a CTE), "is_operator", ...
    public var attributes: [String: String]
    public var children: [SyntaxNode]

    public init(kind: String, expressionClass: String? = nil, role: String, range: UTF16Range? = nil, isRangeExact: Bool = false, attributes: [String: String] = [:], children: [SyntaxNode] = []) {
        self.kind = kind; self.expressionClass = expressionClass; self.role = role; self.range = range
        self.isRangeExact = isRangeExact; self.attributes = attributes; self.children = children
    }

    /// The children with this role, in their order.
    public func children(as role: String) -> [SyntaxNode] { children.filter { $0.role == role } }
    public func child(as role: String) -> SyntaxNode? { children.first { $0.role == role } }
    /// This node and everything under it, parents before children.
    public var all: [SyntaxNode] { [self] + children.flatMap(\.all) }

    // What the editor asks most.
    public var isSelect: Bool { kind == "SELECT_NODE" }
    public var isSetOperation: Bool { kind == "SET_OPERATION_NODE" }
    /// "alias" when the node has one.
    public var alias: String? { attributes["alias"].flatMap { $0.isEmpty ? nil : $0 } }
    /// For a SELECT: the items of its select list.
    public var selectItems: [SyntaxNode] { children(as: "select_list") }
    /// For a SELECT: what it reads from (a table, a join, a subquery; `nil` without FROM).
    public var from: SyntaxNode? { child(as: "from_table").flatMap { $0.kind == "EMPTY" ? nil : $0 } }
    public var whereClause: SyntaxNode? { child(as: "where_clause") }
    public var groupBy: [SyntaxNode] { children(as: "group_expressions") }
    public var having: SyntaxNode? { child(as: "having") }
    /// For a query: the expressions of its ORDER BY.
    public var orderBy: [SyntaxNode] { children.filter { $0.kind == "ORDER_MODIFIER" }.flatMap { $0.all.filter { $0.role == "expression" } } }
    /// For a query: the entries of its WITH clause ("name" in `attributes`, the body as the child).
    public var commonTableExpressions: [SyntaxNode] { children(as: "cte") }
    /// For a set operation: its sides. "setop_type" says which (UNION, EXCEPT, INTERSECT, UNION_BY_NAME).
    public var operands: [SyntaxNode] { isSetOperation ? children(as: "children") : [] }
    /// For a join: its condition.
    public var joinCondition: SyntaxNode? { child(as: "condition") }
    /// For a table in FROM: its name, and what it was written with before it.
    public var tableName: String? { kind == "BASE_TABLE" ? attributes["table_name"] : nil }
    /// For a function call: the function's name and its arguments. (An operator between
    /// operands is a call too: "is_operator" is "true".)
    public var functionName: String? { expressionClass == "FUNCTION" || expressionClass == "WINDOW" ? attributes["function_name"] : nil }
    public var arguments: [SyntaxNode] { functionName == nil ? [] : children.filter { $0.role == "children" || $0.role == "arguments" } }
    /// For a column reference: the names it is written with, the column's last (`["c", "name"]`).
    public var columnPath: [String] { expressionClass == "COLUMN_REF" ? (attributes["column_names"] ?? "").components(separatedBy: "\u{1F}").filter { !$0.isEmpty } : [] }
}

public struct SyntaxTree: Sendable, Equatable {
    /// The query: a SELECT_NODE, a SET_OPERATION_NODE, or what else DuckDB makes of it.
    public var root: SyntaxNode
    public init(root: SyntaxNode) { self.root = root }
    /// Every SELECT in the statement, outer ones first.
    public var selects: [SyntaxNode] { root.all.filter(\.isSelect) }
    /// The innermost node whose range contains the offset.
    public func node(at offset: Int) -> SyntaxNode? {
        var best: SyntaxNode?
        for node in root.all {
            guard let range = node.range, range.lowerBound <= offset, offset <= range.upperBound else { continue }
            if let current = best?.range, current.count < range.count { continue }
            best = node
        }
        return best
    }
}
