// Numbers as JavaScript writes them: Number.prototype.toString, toFixed, toExponential and
// toPrecision (ECMA-262, 21.1.3). d3-format is built on these four, so the port of d3-format
// needs them to give the same digits. Our own code, written from the standard's text.
import Foundation

enum JSNumber {
    /// The shortest digits that read back as `x` and the power of ten of the first digit:
    /// 1234.5 is ("12345", 3). `x` must be finite and greater than zero.
    static func shortest(_ x: Double) -> (digits: String, exponent: Int) {
        // Swift's description is the shortest text that reads back as the same number.
        let text = "\(x)"
        var mantissa = Substring(text), exp = 0
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = text[..<e]
            exp = Int(text[text.index(after: e)...]) ?? 0
        }
        var whole = mantissa, fraction = Substring("")
        if let dot = mantissa.firstIndex(of: ".") {
            whole = mantissa[..<dot]
            fraction = mantissa[mantissa.index(after: dot)...]
        }
        var digits = String(whole) + String(fraction)
        var exponent = exp + whole.count - 1
        // Leading zeros (0.00123) and trailing ones (1.0, 1200.0) are not digits.
        while digits.count > 1, digits.first == "0" { digits.removeFirst(); exponent -= 1 }
        while digits.count > 1, digits.last == "0" { digits.removeLast() }
        return (digits, exponent)
    }

    /// `String(x)` in JavaScript.
    static func string(_ x: Double) -> String {
        if x.isNaN { return "NaN" }
        if x == 0 { return "0" }
        if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
        if x < 0 { return "-" + string(-x) }
        let (digits, e) = shortest(x)
        let k = digits.count, n = e + 1
        if k <= n, n <= 21 { return digits + String(repeating: "0", count: n - k) }
        if 0 < n, n <= 21 { return digits.prefix(n) + "." + digits.dropFirst(n) }
        if -6 < n, n <= 0 { return "0." + String(repeating: "0", count: -n) + digits }
        let sign = e < 0 ? "-" : "+"
        return (k == 1 ? digits : digits.prefix(1) + "." + digits.dropFirst()) + "e" + sign + String(abs(e))
    }

    /// `p` significant digits of `x` (finite, greater than zero) and the power of ten of the first
    /// one, rounded as JavaScript does: of two equally near results the larger.
    static func digits(_ x: Double, significant p: Int) -> (digits: String, exponent: Int) {
        func parts(_ precision: Int) -> (String, Int) {
            let text = String(format: "%.*e", precision, x)
            let e = text.firstIndex(of: "e")!
            let mantissa = text[..<e].replacingOccurrences(of: ".", with: "")
            return (mantissa, Int(text[text.index(after: e)...]) ?? 0)
        }
        let (d, e) = parts(p - 1)
        // printf rounds a tie to even; JavaScript rounds it up. A tie shows as a 5 followed by
        // nothing but zeros when more digits are asked for.
        let (long, longE) = parts(p - 1 + 30)
        let rest = long.dropFirst(p)
        if rest.first == "5", rest.dropFirst().allSatisfy({ $0 == "0" }) {
            var up = Array(long.prefix(p).utf8), i = up.count - 1, carry = true
            while carry, i >= 0 {
                if up[i] == 57 { up[i] = 48; i -= 1 } else { up[i] += 1; carry = false }
            }
            if carry { return ("1" + String(repeating: "0", count: p - 1), longE + 1) }
            return (String(decoding: up, as: UTF8.self), longE)
        }
        return (d, e)
    }

    /// `x.toExponential(p)`; without `p`, as many digits as are needed.
    static func toExponential(_ x: Double, _ p: Int? = nil) -> String {
        if x.isNaN { return "NaN" }
        if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
        if x < 0 { return "-" + toExponential(-x, p) }
        var d: String, e: Int
        if x == 0 { d = String(repeating: "0", count: (p ?? 0) + 1); e = 0 }
        else if let p { (d, e) = digits(x, significant: p + 1) }
        else { (d, e) = shortest(x) }
        let mantissa = d.count == 1 ? d : d.prefix(1) + "." + d.dropFirst()
        return mantissa + "e" + (e < 0 ? "-" : "+") + String(abs(e))
    }

    /// `x.toFixed(p)`.
    static func toFixed(_ x: Double, _ p: Int) -> String {
        if x.isNaN { return "NaN" }
        if abs(x) >= 1e21 { return string(x) }
        if x < 0 {
            return "-" + toFixed(-x, p)
        }
        if x == 0 { return p > 0 ? "0." + String(repeating: "0", count: p) : "0" }
        let short = String(format: "%.*f", p, x)
        let long = String(format: "%.*f", p + 30, x)
        let rest = long.suffix(30)
        guard rest.first == "5", rest.dropFirst().allSatisfy({ $0 == "0" }) else { return short }
        // A tie: up.
        var up = Array(long.dropLast(30).utf8), i = up.count - 1, carry = true
        while carry, i >= 0 {
            if up[i] == 46 { i -= 1; continue }
            if up[i] == 57 { up[i] = 48; i -= 1 } else { up[i] += 1; carry = false }
        }
        var text = String(decoding: up, as: UTF8.self)
        if carry { text = "1" + text }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// `x.toPrecision(p)`.
    static func toPrecision(_ x: Double, _ p: Int) -> String {
        if x.isNaN { return "NaN" }
        if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
        if x < 0 { return "-" + toPrecision(-x, p) }
        if x == 0 { return p > 1 ? "0." + String(repeating: "0", count: p - 1) : "0" }
        let (d, e) = digits(x, significant: p)
        if e < -6 || e >= p {
            return (p == 1 ? d : d.prefix(1) + "." + d.dropFirst()) + "e" + (e < 0 ? "-" : "+") + String(abs(e))
        }
        if e == p - 1 { return d }
        if e >= 0 { return d.prefix(e + 1) + "." + d.dropFirst(e + 1) }
        return "0." + String(repeating: "0", count: -(e + 1)) + d
    }
}
