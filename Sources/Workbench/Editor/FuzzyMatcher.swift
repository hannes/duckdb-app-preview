// How well what was typed matches a suggestion, and which of its characters to set in bold.
import Foundation

/// How a pattern matches a label; lower is better.
public enum MatchTier: Int, Sendable, Comparable {
    /// The same word, whatever its case.
    case exact
    /// The label starts with the pattern.
    case prefix
    /// The pattern is made of beginnings of the label's words: `cn` and `cuna` for
    /// `customer_name`, `rp` for `read_parquet`, `gb` for `GROUP BY`, `oL` for `orderLine`.
    case segments
    /// The pattern is somewhere in the label.
    case substring
    /// The characters of the pattern appear in the label in that order.
    case subsequence

    public static func < (a: MatchTier, b: MatchTier) -> Bool { a.rawValue < b.rawValue }
}

public struct FuzzyMatch: Sendable, Equatable {
    public var tier: MatchTier
    /// Among matches of one tier, lower is better (a shorter label, an earlier place).
    public var penalty: Int
    /// The matched characters of the label, as UTF-16 ranges in order, neighbours joined.
    public var ranges: [NSRange]
}

public enum FuzzyMatcher {
    /// `nil` when `pattern` does not match `label` at all. An empty pattern matches
    /// everything as a prefix, with nothing to highlight. Case is ignored.
    public static func match(_ pattern: String, in label: String) -> FuzzyMatch? {
        let needle = folded(pattern)
        guard !needle.isEmpty else { return FuzzyMatch(tier: .prefix, penalty: 0, ranges: []) }
        let original = Array(label.utf16)
        // (Unit for unit beside the label: the places that are found are places in the label.)
        let hay = folded(label)
        let aligned = original.count == hay.count
        guard needle.count <= hay.count else { return nil }

        if hay.starts(with: needle) {
            let rest = hay.count - needle.count
            return FuzzyMatch(tier: rest == 0 ? .exact : .prefix, penalty: rest, ranges: [NSRange(location: 0, length: needle.count)])
        }
        if aligned, let places = segmentMatch(needle, hay, starts: segmentStarts(original)) {
            return FuzzyMatch(tier: .segments, penalty: (places.first ?? 0) * 100 + hay.count, ranges: join(places))
        }
        if let at = find(needle, in: hay) {
            return FuzzyMatch(tier: .substring, penalty: at * 100 + hay.count, ranges: [NSRange(location: at, length: needle.count)])
        }
        // Single letters scattered over a name mean nothing, and neither does a match that
        // begins in the middle of a word (`or` in `customer_id`).
        guard needle.count >= 2, aligned else { return nil }
        for first in segmentStarts(original) where hay[first] == needle[0] {
            var places = [first]
            var from = first + 1
            for unit in needle.dropFirst() {
                guard from < hay.count, let at = hay[from...].firstIndex(of: unit) else { places = []; break }
                places.append(at)
                from = at + 1
            }
            guard !places.isEmpty else { continue }
            let spread = (places.last ?? 0) - (places.first ?? 0) - (needle.count - 1)
            return FuzzyMatch(tier: .subsequence, penalty: spread * 100 + hay.count, ranges: join(places))
        }
        return nil
    }

    /// The text in lower case, with as many UTF-16 units as it has: a character that is longer in lower case (İ
    /// is i and a dot above) stays as it is, so that an offset in what is given back is an offset in the text.
    static func folded(_ text: String) -> [UInt16] {
        let low = Array(text.lowercased().utf16)
        guard low.count != text.utf16.count else { return low }
        var out: [UInt16] = []
        for character in text {
            let own = String(character)
            let lower = own.lowercased()
            out.append(contentsOf: lower.utf16.count == own.utf16.count ? lower.utf16 : own.utf16)
        }
        return out
    }

    private static func find(_ needle: [UInt16], in hay: [UInt16]) -> Int? {
        guard needle.count <= hay.count else { return nil }
        for start in 0...(hay.count - needle.count) where hay[start] == needle[0] {
            var same = true
            for index in 1..<needle.count where hay[start + index] != needle[index] { same = false; break }
            if same { return start }
        }
        return nil
    }

    private static func isAlphanumeric(_ unit: UInt16) -> Bool {
        guard let scalar = UnicodeScalar(unit) else { return true }       // half of a surrogate pair: part of a word
        return CharacterSet.alphanumerics.contains(scalar)
    }
    private static func isUpper(_ unit: UInt16) -> Bool { UnicodeScalar(unit).map { CharacterSet.uppercaseLetters.contains($0) } ?? false }
    private static func isLower(_ unit: UInt16) -> Bool { UnicodeScalar(unit).map { CharacterSet.lowercaseLetters.contains($0) } ?? false }
    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 0x30 && unit <= 0x39 }

    /// Where the words of a name begin: at its start, after `_`, a space, a dot or any other
    /// separator, at a capital after a small letter, at a digit after a letter.
    static func segmentStarts(_ units: [UInt16]) -> [Int] {
        var starts: [Int] = []
        for (index, unit) in units.enumerated() where isAlphanumeric(unit) {
            if index == 0 { starts.append(0); continue }
            let previous = units[index - 1]
            if !isAlphanumeric(previous) || (isUpper(unit) && isLower(previous)) || (isDigit(unit) && !isDigit(previous)) {
                starts.append(index)
            }
        }
        return starts
    }

    /// Splits the pattern into pieces that are each the beginning of a later word of the label.
    /// Returns the matched places, or `nil`. (Names are short: the search is tiny.)
    private static func segmentMatch(_ needle: [UInt16], _ hay: [UInt16], starts: [Int]) -> [Int]? {
        guard starts.count > 1 else { return nil }
        var failed = Set<Int>()                    // (needle index, segment index) known not to work
        func attempt(_ n: Int, _ s: Int) -> [Int]? {
            if n == needle.count { return [] }
            guard s < starts.count else { return nil }
            let key = n * (starts.count + 1) + s
            if failed.contains(key) { return nil }
            // Use this word: as many characters as fit, fewest last, so that `cuna` takes `cu`.
            let wordEnd = s + 1 < starts.count ? starts[s + 1] : hay.count
            var length = 0
            while n + length < needle.count, starts[s] + length < wordEnd, hay[starts[s] + length] == needle[n + length] { length += 1 }
            while length > 0 {
                if let rest = attempt(n + length, s + 1) { return Array(starts[s]..<(starts[s] + length)) + rest }
                length -= 1
            }
            // Or leave this word out.
            if let rest = attempt(n, s + 1) { return rest }
            failed.insert(key)
            return nil
        }
        return attempt(0, 0)
    }

    private static func join(_ places: [Int]) -> [NSRange] {
        var ranges: [NSRange] = []
        for place in places {
            if let last = ranges.last, last.location + last.length == place {
                ranges[ranges.count - 1].length += 1
            } else {
                ranges.append(NSRange(location: place, length: 1))
            }
        }
        return ranges
    }
}
