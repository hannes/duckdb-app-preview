// Which colour a token gets: the roles of DuckDB's colour scheme (LauncherCore.DuckDBColors
// has the values; the app target maps a role to its colour, so that the editor and the
// terminal show the same colour for the same kind of token).
import Foundation
import DuckDBEngine

/// The colours of the scheme a token can have. `plain` is the text colour (identifiers,
/// operators, semicolons) and is not painted at all.
public enum SyntaxRole: UInt8, Sendable, CaseIterable {
    case plain, keyword, string, number, comment, function
}

public struct ColorRun: Sendable, Equatable {
    public var range: NSRange
    public var role: SyntaxRole
    public init(range: NSRange, role: SyntaxRole) {
        self.range = range
        self.role = role
    }
}

public enum SyntaxColoring {
    /// The role of the token at `index`. An identifier directly followed by an opening
    /// parenthesis is a function name, as on duckdb.org (the tokenizer has no such kind).
    public static func role(of index: Int, in snapshot: SyntaxSnapshot) -> SyntaxRole {
        let token = snapshot.tokens[index]
        switch token.kind {
        case .keyword: return .keyword
        case .string: return .string
        case .number: return .number
        case .comment: return .comment
        case .operator, .terminator: return .plain
        case .identifier:
            guard index + 1 < snapshot.tokens.count else { return .plain }
            let next = snapshot.tokens[index + 1]
            guard next.kind == .operator, next.range.lowerBound == token.range.upperBound,
                  snapshot.source.character(at: next.range.lowerBound) == 0x28 else { return .plain }
            // A quoted identifier before a parenthesis is a table with a column list more
            // often than a function.
            return snapshot.source.character(at: token.range.lowerBound) == 0x22 ? .plain : .function
        }
    }

    /// The coloured stretches of the tokens that intersect `range` (all of them without one),
    /// in order; `plain` tokens are left out.
    public static func runs(in snapshot: SyntaxSnapshot, range: UTF16Range? = nil) -> [ColorRun] {
        let indexes = range.map { snapshot.tokenIndexes(in: $0) } ?? 0..<snapshot.tokens.count
        var runs: [ColorRun] = []
        runs.reserveCapacity(indexes.count)
        for index in indexes {
            let role = role(of: index, in: snapshot)
            if role != .plain { runs.append(ColorRun(range: NSRange(snapshot.tokens[index].range), role: role)) }
        }
        return runs
    }

    /// The part of a text that has to be coloured again after an edit, found by comparing the
    /// tokens before and after it: the edited characters, and from the first token that
    /// differs to the last one that does. Tokens behind the edit that only moved are not in
    /// it (the temporary attributes of a text view move with its text), so typing in one
    /// statement of a long script colours a few tokens; opening a string or a comment colours
    /// everything down to where it ends, as it must.
    ///
    /// `edited` is the range of the new characters in the new text, `delta` the change of
    /// length (as `NSTextStorage` reports them). The result is in the new text.
    public static func dirtyRange(old: [Token], new: [Token], edited: NSRange, delta: Int, newLength: Int) -> UTF16Range {
        let shortest = min(old.count, new.count)
        var prefix = 0
        // A token is the same only if it is also clear of the edit: a token of the same kind
        // in the same place can be other characters (`,` replaced by `(`).
        while prefix < shortest, old[prefix] == new[prefix], new[prefix].range.upperBound <= edited.location { prefix += 1 }
        var suffix = 0
        let editEnd = edited.location + edited.length
        while suffix < shortest - prefix {
            let a = old[old.count - 1 - suffix], b = new[new.count - 1 - suffix]
            guard a.kind == b.kind, b.range.lowerBound >= editEnd, a.range.lowerBound + delta == b.range.lowerBound,
                  a.range.upperBound + delta == b.range.upperBound else { break }
            suffix += 1
        }
        var lower = edited.location, upper = edited.location + edited.length
        if prefix < new.count - suffix {
            lower = min(lower, new[prefix].range.lowerBound)
            upper = max(upper, new[new.count - suffix - 1].range.upperBound)
        }
        if prefix < old.count - suffix {
            // Old places: before the edit they are the new places, behind it they moved.
            func moved(_ offset: Int) -> Int { offset <= edited.location ? offset : max(edited.location, offset + delta) }
            lower = min(lower, moved(old[prefix].range.lowerBound))
            upper = max(upper, moved(old[old.count - suffix - 1].range.upperBound))
        }
        // One token further back: a function name is coloured by the parenthesis behind it.
        if prefix > 0 { lower = min(lower, new[prefix - 1].range.lowerBound) }
        lower = max(0, min(lower, newLength))
        return lower..<max(lower, min(upper, newLength))
    }
}

/// Where the lines of a text start: for the line numbers of the gutter.
public struct LineIndex: Sendable, Equatable {
    /// The UTF-16 offset of the first character of every line; the first is 0. A text that
    /// ends in a line break has an empty last line.
    public private(set) var starts: [Int] = [0]
    public private(set) var length = 0

    public init(_ text: String = "") {
        self.init(source: text as NSString)
    }

    /// The line starts in `range` of `whole` (the offsets behind line breaks that are in it).
    private static func breaks(in whole: NSString, range: NSRange) -> [Int] {
        var found: [Int] = []
        guard range.length > 0 else { return found }
        var buffer = [unichar](repeating: 0, count: min(range.length, 16_384))
        var offset = range.location
        let end = range.location + range.length
        while offset < end {
            let count = min(buffer.count, end - offset)
            buffer.withUnsafeMutableBufferPointer { whole.getCharacters($0.baseAddress!, range: NSRange(location: offset, length: count)) }
            for index in 0..<count {
                let unit = buffer[index]
                if unit == 0x0A || unit == 0x2028 || unit == 0x2029 {
                    found.append(offset + index + 1)
                } else if unit == 0x0D {
                    let at = offset + index + 1
                    let next: unichar = index + 1 < count ? buffer[index + 1] : (at < whole.length ? whole.character(at: at) : 0)
                    if next != 0x0A { found.append(at) }
                }
            }
            offset += count
        }
        return found
    }

    /// Brings the index up to date after an edit of `whole` (which has the new text): only
    /// the lines the edit touches are read again, the starts behind it are moved.
    /// `edited` is the range of the new characters, `delta` the change of length.
    public mutating func apply(edited: NSRange, delta: Int, in whole: NSString) {
        let newLength = whole.length
        guard newLength == length + delta else { return self = LineIndex(source: whole) }
        // One character more on both sides: a CR and an LF that the edit brings together or
        // parts change what counts as a break.
        let from = max(0, edited.location - 1)
        let oldEnd = edited.location + edited.length - delta + 1               // in the old text
        let newEnd = min(newLength, edited.location + edited.length + 1)
        // Starts in (from, oldEnd] of the old text go; those of the new text's stretch come.
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= from { low = middle + 1 } else { high = middle }
        }
        var end = low
        while end < starts.count, starts[end] <= oldEnd { end += 1 }
        let fresh = LineIndex.breaks(in: whole, range: NSRange(location: from, length: newEnd - from)).filter { $0 > from }
        starts.replaceSubrange(low..<end, with: fresh)
        if delta != 0 {
            let first = low + fresh.count
            starts.withUnsafeMutableBufferPointer { buffer in
                for position in first..<buffer.count { buffer[position] += delta }
            }
        }
        length = newLength
    }

    public init(source whole: NSString) {
        length = whole.length
        guard length > 0 else { return }
        // Read in chunks: character(at:) one by one is slow on a bridged string.
        var buffer = [unichar](repeating: 0, count: min(length, 16_384))
        var offset = 0
        while offset < length {
            let count = min(buffer.count, length - offset)
            buffer.withUnsafeMutableBufferPointer { whole.getCharacters($0.baseAddress!, range: NSRange(location: offset, length: count)) }
            for index in 0..<count {
                let unit = buffer[index]
                if unit == 0x0A {
                    starts.append(offset + index + 1)
                } else if unit == 0x0D {
                    // CR LF is one break; a lone CR is one as well.
                    let next: unichar = index + 1 < count ? buffer[index + 1] : (offset + index + 1 < length ? whole.character(at: offset + index + 1) : 0)
                    if next != 0x0A { starts.append(offset + index + 1) }
                } else if unit == 0x2028 || unit == 0x2029 {
                    starts.append(offset + index + 1)
                }
            }
            offset += count
        }
    }

    public var count: Int { starts.count }

    /// The line (from 0) that holds the character at `offset`; the last line for the end.
    public func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    /// The range of line `line` without what comes after it; with its line break when
    /// `includingBreak`.
    public func range(of line: Int) -> NSRange {
        let start = starts[line]
        let end = line + 1 < starts.count ? starts[line + 1] : length
        return NSRange(location: start, length: end - start)
    }
}
