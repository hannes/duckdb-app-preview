// Nested values (lists, structs, maps, unions) as structure, for a grid that draws them itself
// instead of showing DuckDB's printed form, and for a cell inspector.
//
// The structure is read from the typed values (the vectors of the result), not parsed back
// from text. The leaves are text as DuckDB itself casts each value to VARCHAR, so decimals,
// large integers and timestamps are exact.
import Foundation

public enum ScalarKind: String, Sendable, CaseIterable {
    case number, string, boolean, temporal, blob
    /// The text is JSON (a column or field of the JSON type): pretty-print it in an inspector.
    case json
    case other
}

public struct NestedField: Sendable, Equatable {
    public var name: String
    public var value: NestedValue
    public init(name: String, value: NestedValue) {
        self.name = name
        self.value = value
    }
}

public struct NestedEntry: Sendable, Equatable {
    public var key: NestedValue
    public var value: NestedValue
    public init(key: NestedValue, value: NestedValue) {
        self.key = key
        self.value = value
    }
}

public indirect enum NestedValue: Sendable, Equatable {
    case null
    /// A value that is not nested: its text as DuckDB writes it, and what kind of value it is.
    case scalar(text: String, kind: ScalarKind)
    /// A LIST or ARRAY. `count` is the real number of elements; fewer are there when the value
    /// was cut at a bound (`NestedBounds`).
    case list([NestedValue], count: Int)
    /// A STRUCT: its fields in order.
    case structure([NestedField])
    /// A MAP: its entries in order. `count` as for a list.
    case map([NestedEntry], count: Int)
    /// A UNION: the member that is set.
    case union(tag: String, value: NestedValue)
    /// Something is here, but it lies deeper than the bound on depth, or the cell had reached
    /// its bound on elements: ask for the cell on its own (`ResultHandle.cell(row:column:)`).
    case truncated

    /// Whether the value is not all there when it was read with these bounds: something was left out
    /// (`isTruncated`), or a text in it is longer than the bound on texts, which is how a text that was cut
    /// looks (its beginning and "…"; one that fits is never longer).
    public func isCut(at bounds: NestedBounds) -> Bool {
        switch self {
        case .null: return false
        case .scalar(let text, _): return text.utf16.count > bounds.textLength
        case .truncated: return true
        case .list(let elements, let count): return elements.count < count || elements.contains { $0.isCut(at: bounds) }
        case .structure(let fields): return fields.contains { $0.value.isCut(at: bounds) }
        case .map(let entries, let count): return entries.count < count || entries.contains { $0.key.isCut(at: bounds) || $0.value.isCut(at: bounds) }
        case .union(_, let value): return value.isCut(at: bounds)
        }
    }

    /// Whether anything of the value was left out at a bound.
    public var isTruncated: Bool {
        switch self {
        case .null, .scalar: return false
        case .truncated: return true
        case .list(let elements, let count): return elements.count < count || elements.contains { $0.isTruncated }
        case .structure(let fields): return fields.contains { $0.value.isTruncated }
        case .map(let entries, let count): return entries.count < count || entries.contains { $0.key.isTruncated || $0.value.isTruncated }
        case .union(_, let value): return value.isTruncated
        }
    }

    /// The value in SQL: what can be pasted into a statement and gives the value back
    /// (`[1, 2]`, `{'a': 1, 'b': 'text'}`, `MAP {'k': 1}`, strings in quotes with their quotes
    /// doubled). This is what copying a cell puts on the pasteboard, whatever the grid draws.
    /// Dates, times and binary values are written as quoted text, which DuckDB converts where
    /// the type is known from the context; a value that was cut is written as far as it is there.
    public var sqlText: String {
        switch self {
        case .null: return "NULL"
        case .truncated: return "NULL /* cut */"
        case .scalar(let text, let kind):
            switch kind {
            case .boolean: return text
            // (nan, inf and -inf are not numbers one can write: as text, converted.)
            case .number: return text.first.map { $0.isNumber || $0 == "-" && text.dropFirst().first?.isNumber == true } == true ? text : "'\(text)'::DOUBLE"
            default: return "'" + text.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
            }
        case .list(let elements, _): return "[" + elements.map(\.sqlText).joined(separator: ", ") + "]"
        case .structure(let fields):
            return "{" + fields.map { "'" + $0.name.replacingOccurrences(of: "'", with: "''", options: .literal) + "': " + $0.value.sqlText }.joined(separator: ", ") + "}"
        case .map(let entries, _): return "MAP {" + entries.map { $0.key.sqlText + ": " + $0.value.sqlText }.joined(separator: ", ") + "}"
        // (The tag is a name: quoted, whatever it is, a space or a reserved word in it would end the statement.)
        case .union(let tag, let value): return "union_value(\"" + tag.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\" := " + value.sqlText + ")"
        }
    }
}

/// How much of a nested value is read.
public struct NestedBounds: Sendable, Equatable {
    /// At most this many elements of one list or entries of one map.
    public var elementsPerList: Int
    /// Levels of nesting; what lies deeper is `.truncated`.
    public var depth: Int
    /// At most this many values in one cell altogether.
    public var valuesPerCell: Int
    /// Text of one leaf beyond this many UTF-16 units is cut and ends in "…".
    public var textLength: Int

    public init(elementsPerList: Int, depth: Int, valuesPerCell: Int, textLength: Int) {
        self.elementsPerList = elementsPerList
        self.depth = depth
        self.valuesPerCell = valuesPerCell
        self.textLength = textLength
    }
    /// For the cells of a page of the grid: enough to draw a cell, never enough to hurt.
    public static let page = NestedBounds(elementsPerList: 200, depth: 16, valuesPerCell: 2_000, textLength: 4_000)
    /// For one cell in an inspector.
    public static let cell = NestedBounds(elementsPerList: 100_000, depth: 64, valuesPerCell: 1_000_000, textLength: 16_000_000)
}

/// What kind of nesting a column has: the grid leaves the outer brackets away and says it in the header.
public enum NestedKind: String, Sendable, CaseIterable {
    case list, array, structure, map, union
}

public extension ResultColumn {
    /// `nil` for a column that is not a LIST, ARRAY, STRUCT, MAP or UNION.
    var nestedKind: NestedKind? { TypeShape(typeName).kind }

    /// The type for a column header: as `typeName`, but a long STRUCT, MAP or UNION is
    /// shortened to its field names, and beyond a few of them to a count
    /// (`STRUCT(a, b, c, … 12 fields)`, `STRUCT(a, b)[]`, `MAP(VARCHAR, …)`). `typeName` is the full type.
    var shortTypeName: String { TypeShape(typeName).short }
}

/// A type as DuckDB writes it, taken apart: STRUCT(name type, ...), MAP(k, v), UNION(name type, ...),
/// a type followed by [] or [n], or a leaf.
indirect enum TypeShape: Equatable {
    case leaf(String)
    case list(TypeShape)
    case array(TypeShape, Int)
    case structure([(name: String, type: TypeShape)])
    case map(TypeShape, TypeShape)
    case union([(name: String, type: TypeShape)])

    static func == (a: TypeShape, b: TypeShape) -> Bool { a.castType == b.castType && a.short == b.short }

    init(_ text: String) {
        var parser = TypeParser(text)
        self = parser.type()
    }

    var kind: NestedKind? {
        switch self {
        case .leaf: return nil
        case .list: return .list
        case .array: return .array
        case .structure: return .structure
        case .map: return .map
        case .union: return .union
        }
    }

    /// The same type with every leaf VARCHAR: casting a value to it makes DuckDB write every
    /// leaf as text, exactly as it would in the grid.
    var castType: String {
        switch self {
        case .leaf: return "VARCHAR"
        case .list(let element): return element.castType + "[]"
        case .array(let element, let size): return element.castType + "[\(size)]"
        case .structure(let fields): return "STRUCT(" + fields.map { TypeShape.quote($0.name) + " " + $0.type.castType }.joined(separator: ", ") + ")"
        case .map(let key, let value): return "MAP(" + key.castType + ", " + value.castType + ")"
        case .union(let members): return "UNION(" + members.map { TypeShape.quote($0.name) + " " + $0.type.castType }.joined(separator: ", ") + ")"
        }
    }
    private static func quote(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\"" }

    var short: String {
        func names(_ fields: [(name: String, type: TypeShape)], _ word: String) -> String {
            let shown = fields.prefix(3).map(\.name).joined(separator: ", ")
            return fields.count > 3 ? "\(shown), … \(fields.count) \(word)" : shown
        }
        switch self {
        case .leaf(let name): return name
        case .list(let element): return element.short + "[]"
        case .array(let element, let size): return element.short + "[\(size)]"
        case .structure(let fields): return "STRUCT(" + names(fields, "fields") + ")"
        case .map(let key, let value):
            if case .leaf = value { return "MAP(\(key.short), \(value.short))" }
            return "MAP(\(key.short), …)"
        case .union(let members): return "UNION(" + names(members, "members") + ")"
        }
    }

    /// What kind of scalar a leaf type is.
    static func scalarKind(_ leaf: String) -> ScalarKind {
        if leaf.uppercased() == "JSON" { return .json }
        switch columnClass(ofTypeNamed: leaf) {
        case .number: return .number
        case .text: return .string
        case .boolean: return .boolean
        case .temporal: return .temporal
        case .binary: return .blob
        case .nested, .other: return .other
        }
    }
}

private struct TypeParser {
    private let characters: [Character]
    private var position = 0
    init(_ text: String) { characters = Array(text) }

    private mutating func skipSpaces() { while position < characters.count, characters[position] == " " { position += 1 } }
    private func hasPrefix(_ word: String) -> Bool {
        let end = position + word.count
        return end <= characters.count && String(characters[position..<end]).uppercased() == word
    }

    mutating func type() -> TypeShape {
        skipSpaces()
        var base: TypeShape
        if hasPrefix("STRUCT(") {
            position += 7
            base = .structure(fields())
        } else if hasPrefix("UNION(") {
            position += 6
            base = .union(fields())
        } else if hasPrefix("MAP(") {
            position += 4
            let key = type()
            skipSpaces()
            if position < characters.count, characters[position] == "," { position += 1 }
            let value = type()
            skipSpaces()
            if position < characters.count, characters[position] == ")" { position += 1 }
            base = .map(key, value)
        } else {
            // A leaf: up to a comma, a closing parenthesis or a bracket of this level; its own
            // parentheses (DECIMAL(12,2), ENUM('a', 'b')) and quotes belong to it.
            let start = position
            var depth = 0
            while position < characters.count {
                let c = characters[position]
                if c == "'" {
                    position += 1
                    while position < characters.count, characters[position] != "'" { position += 1 }
                } else if c == "(" { depth += 1 } else if c == ")" {
                    if depth == 0 { break }
                    depth -= 1
                } else if depth == 0, c == "," || c == "[" { break }
                position += 1
            }
            base = .leaf(String(characters[start..<min(position, characters.count)]).trimmingCharacters(in: .whitespaces))
        }
        // [] and [n], as often as they come.
        while true {
            skipSpaces()
            guard position < characters.count, characters[position] == "[" else { break }
            var end = position + 1
            while end < characters.count, characters[end] != "]" { end += 1 }
            let inside = String(characters[(position + 1)..<min(end, characters.count)])
            base = Int(inside).map { .array(base, $0) } ?? .list(base)
            position = min(end + 1, characters.count)
        }
        return base
    }

    /// name type, name type, ... up to the closing parenthesis.
    private mutating func fields() -> [(name: String, type: TypeShape)] {
        var out: [(name: String, type: TypeShape)] = []
        while position < characters.count {
            skipSpaces()
            if characters[position] == ")" { position += 1; break }
            var name = ""
            if characters[position] == "\"" {
                position += 1
                while position < characters.count {
                    if characters[position] == "\"" {
                        if position + 1 < characters.count, characters[position + 1] == "\"" { name.append("\""); position += 2; continue }
                        position += 1
                        break
                    }
                    name.append(characters[position])
                    position += 1
                }
            } else {
                while position < characters.count, characters[position] != " ", characters[position] != ")", characters[position] != "," {
                    name.append(characters[position])
                    position += 1
                }
            }
            let fieldType = type()
            out.append((name, fieldType))
            skipSpaces()
            if position < characters.count, characters[position] == "," { position += 1 }
        }
        return out
    }
}
