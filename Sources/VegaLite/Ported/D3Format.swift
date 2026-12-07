// Ported from d3-format 3.1.2 (ISC, Copyright 2010-2026 Mike Bostock): src/formatSpecifier.js,
// locale.js, formatTypes.js, formatDecimal.js, formatPrefixAuto.js, formatRounded.js,
// formatGroup.js, formatTrim.js, exponent.js, precisionFixed.js, precisionPrefix.js,
// precisionRound.js. The default (en-US) locale only; the types b, o, x, X and c are left out.
import Foundation

public struct FormatSpecifier: Equatable, Sendable {
    public var fill: Character = " "
    public var align: Character = ">"
    public var sign: Character = "-"
    public var symbol = ""
    public var zero = false
    public var width: Int?
    public var comma = false
    public var precision: Int?
    public var trim = false
    public var type = ""

    public init() {}

    /// `[[fill]align][sign][symbol][0][width][,][.precision][~][type]`; `nil` when the text is not one.
    public init?(_ specifier: String) {
        let s = Array(specifier)
        var i = 0
        if s.count >= 2, "<>=^".contains(s[1]) { fill = s[0]; align = s[1]; i = 2 }
        else if let c = s.first, "<>=^".contains(c) { align = c; i = 1 }
        if i < s.count, "+-( ".contains(s[i]) { sign = s[i]; i += 1 }
        if i < s.count, "$#".contains(s[i]) { symbol = String(s[i]); i += 1 }
        if i < s.count, s[i] == "0" { zero = true; i += 1 }
        var digits = ""
        while i < s.count, s[i].isASCII, s[i].isNumber { digits.append(s[i]); i += 1 }
        if !digits.isEmpty { width = Int(digits) }
        if i < s.count, s[i] == "," { comma = true; i += 1 }
        if i < s.count, s[i] == "." {
            var p = ""
            var j = i + 1
            while j < s.count, s[j].isASCII, s[j].isNumber { p.append(s[j]); j += 1 }
            guard !p.isEmpty else { return nil }
            precision = Int(p)
            i = j
        }
        if i < s.count, s[i] == "~" { trim = true; i += 1 }
        if i < s.count, s[i].isASCII, s[i].isLetter || s[i] == "%" { type = String(s[i]); i += 1 }
        guard i == s.count else { return nil }
    }
}

public enum D3Format {
    static let prefixes = ["y", "z", "a", "f", "p", "n", "µ", "m", "", "k", "M", "G", "T", "P", "E", "Z", "Y"]
    static let types: Set<String> = ["%", "d", "e", "f", "g", "p", "r", "s"]
    public static let minus = "\u{2212}"

    /// The coefficient's digits and the power of ten of the first one; `nil` for 0, NaN, ±Infinity.
    static func decimalParts(_ x: Double, _ p: Int? = nil) -> (String, Int)? {
        guard x.isFinite, x != 0 else { return nil }
        let x = abs(x)
        if let p, p > 0 { return JSNumber.digits(x, significant: p) }
        return JSNumber.shortest(x)
    }

    static func exponent(_ x: Double) -> Double {
        decimalParts(abs(x)).map { Double($0.1) } ?? .nan
    }

    /// `Math.max(0, x)`: not a number when `x` is not one (Swift's `max` would give 0).
    static func atLeastZero(_ x: Double) -> Double { x.isNaN ? .nan : max(0, x) }

    public static func precisionFixed(_ step: Double) -> Double { atLeastZero(-exponent(abs(step))) }

    public static func precisionPrefix(_ step: Double, _ value: Double) -> Double {
        let e = exponent(value)
        if e.isNaN { return .nan }
        return atLeastZero(max(-8, min(8, (e / 3).rounded(.down))) * 3 - exponent(abs(step)))
    }

    public static func precisionRound(_ step: Double, _ maximum: Double) -> Double {
        let step = abs(step), m = abs(maximum) - step
        return atLeastZero(exponent(m) - exponent(step)) + 1
    }

    static func formatDecimal(_ x: Double) -> String {
        let r = D3Array.jsRound(x)
        guard abs(r) >= 1e21, r.isFinite else { return JSNumber.string(r) }
        // Every digit, where String(x) would turn to an exponent.
        let (digits, e) = JSNumber.shortest(abs(r))
        return (r < 0 ? "-" : "") + digits + String(repeating: "0", count: max(0, e + 1 - digits.count))
    }

    static func formatRounded(_ x: Double, _ p: Int) -> String {
        guard let (coefficient, exponent) = decimalParts(x, p) else { return JSNumber.string(x) }
        if exponent < 0 { return "0." + String(repeating: "0", count: -exponent - 1) + coefficient }
        if coefficient.count > exponent + 1 { return coefficient.prefix(exponent + 1) + "." + coefficient.dropFirst(exponent + 1) }
        return coefficient + String(repeating: "0", count: exponent - coefficient.count + 1)
    }

    /// The text and the exponent of the SI prefix it was written for.
    static func formatPrefixAuto(_ x: Double, _ p: Int) -> (String, Int?) {
        guard let (coefficient, exponent) = decimalParts(x, p) else { return (JSNumber.toPrecision(x, p), nil) }
        let prefixExponent = max(-8, min(8, Int((Double(exponent) / 3).rounded(.down)))) * 3
        let i = exponent - prefixExponent + 1, n = coefficient.count
        let text: String
        if i == n { text = coefficient }
        else if i > n { text = coefficient + String(repeating: "0", count: i - n) }
        else if i > 0 { text = coefficient.prefix(i) + "." + coefficient.dropFirst(i) }
        else { text = "0." + String(repeating: "0", count: -i) + (decimalParts(x, max(0, p + i - 1))?.0 ?? "") }
        return (text, prefixExponent)
    }

    static func formatTrim(_ s: String) -> String {
        let c = Array(s)
        let n = c.count
        var i0 = -1, i1 = 0, i = 1
        scan: while i < n {
            switch c[i] {
            case ".": i0 = i; i1 = i
            case "0": if i0 == 0 { i0 = i }; i1 = i
            default:
                guard let digit = c[i].wholeNumberValue, digit != 0 else { break scan }
                if i0 > 0 { i0 = 0 }
            }
            i += 1
        }
        return i0 > 0 ? String(c[..<i0]) + String(c[(i1 + 1)...]) : s
    }

    static func group(_ value: String, _ width: Int) -> String {
        let v = Array(value)
        var i = v.count, t: [String] = [], g = 3, length = 0
        while i > 0, g > 0 {
            if length + g + 1 > width { g = max(1, width - length) }
            let start = max(0, i - g)
            t.append(String(v[start..<i]))
            i = start
            length += g + 1
            if length > width { break }
            g = 3
        }
        return t.reversed().joined(separator: ",")
    }

    /// `d3.format(specifier)`.
    public static func format(_ specifier: FormatSpecifier, suffix extraSuffix: String = "") -> (Double) -> String {
        var s = specifier
        if s.type == "n" { s.comma = true; s.type = "g" }
        else if !types.contains(s.type) {
            if s.precision == nil { s.precision = 12 }
            s.trim = true
            s.type = "g"
        }
        if s.zero || (s.fill == "0" && s.align == "=") { s.zero = true; s.fill = "0"; s.align = "=" }
        let type = s.type
        let prefix = s.symbol == "$" ? "$" : ""
        let suffix = (type == "%" || type == "p" ? "%" : "") + extraSuffix
        let precision: Int = s.precision.map { "gprs".contains(type) ? max(1, min(21, $0)) : max(0, min(20, $0)) } ?? 6
        let spec = s

        return { input in
            var valueNegative = input < 0 || (input == 0 && input.sign == .minus)
            var value: String
            var prefixExponent: Int?
            let x = abs(input)
            if input.isNaN { value = "NaN" } else {
                switch type {
                case "%": value = JSNumber.toFixed(x * 100, precision)
                case "d": value = formatDecimal(x)
                case "e": value = JSNumber.toExponential(x, precision)
                case "f": value = JSNumber.toFixed(x, precision)
                case "g": value = JSNumber.toPrecision(x, precision)
                case "p": value = formatRounded(x * 100, precision)
                case "r": value = formatRounded(x, precision)
                default: (value, prefixExponent) = formatPrefixAuto(x, precision)
                }
            }
            if spec.trim { value = formatTrim(value) }
            if valueNegative, Double(value) == 0, spec.sign != "+" { valueNegative = false }
            let valuePrefix = (valueNegative ? (spec.sign == "(" ? "(" : minus) : (spec.sign == "-" || spec.sign == "(" ? "" : String(spec.sign))) + prefix
            var valueSuffix = (type == "s" && !input.isNaN ? prefixExponent.map { prefixes[8 + $0 / 3] } ?? "" : "") + suffix + (valueNegative && spec.sign == "(" ? ")" : "")
            // The whole part can be grouped; the fraction or exponent after it cannot.
            if let cut = value.firstIndex(where: { !("0"..."9").contains($0) }) {
                valueSuffix = String(value[cut...]) + valueSuffix
                value = String(value[..<cut])
            }
            if spec.comma, !spec.zero { value = group(value, .max) }
            let length = valuePrefix.count + value.count + valueSuffix.count
            var padding = spec.width.map { length < $0 ? String(repeating: spec.fill, count: $0 - length) : "" } ?? ""
            if spec.comma, spec.zero {
                value = group(padding + value, padding.isEmpty ? .max : (spec.width ?? 0) - valueSuffix.count)
                padding = ""
            }
            switch spec.align {
            case "<": return valuePrefix + value + valueSuffix + padding
            case "=": return valuePrefix + padding + value + valueSuffix
            case "^":
                let half = padding.count >> 1
                return String(padding.prefix(half)) + valuePrefix + value + valueSuffix + String(padding.dropFirst(half))
            default: return padding + valuePrefix + value + valueSuffix
            }
        }
    }

    /// `d3.format("…")`; `nil` when the specifier is not valid.
    public static func format(_ specifier: String) -> ((Double) -> String)? {
        FormatSpecifier(specifier).map { format($0) }
    }

    /// `d3.formatPrefix(specifier, value)`: every number with the SI prefix that suits `value`.
    public static func formatPrefix(_ specifier: FormatSpecifier, _ value: Double) -> (Double) -> String {
        let e = max(-8, min(8, (exponent(value) / 3).rounded(.down))) * 3
        let k = pow(10, -e)
        var s = specifier
        s.type = "f"
        let f = format(s, suffix: e.isNaN ? "" : prefixes[8 + Int(e) / 3])
        return { f(k * $0) }
    }
}
