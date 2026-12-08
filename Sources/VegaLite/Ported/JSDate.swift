// A point in time as JavaScript's Date sees it in local time: the getters (getFullYear,
// getMonth, …) and `new Date(year, month, day, hours, minutes, seconds, milliseconds)` with
// its overflow rules (ECMA-262, 21.4). d3-time and vega-time are written against these, so
// their ports need the same behaviour, including at a change to and from summer time. Times
// are milliseconds since 1970 (UTC), as in JavaScript. Our own code, from the standard's text;
// the civil-date arithmetic is the well-known days-from-civil algorithm.
import Foundation

public struct JSDate: Sendable {
    public var timeZone: TimeZone

    public init(timeZone: TimeZone = .current) { self.timeZone = timeZone }

    public struct Fields: Equatable, Sendable {
        public var year: Int
        /// 0 is January.
        public var month: Int
        public var date: Int
        public var hours: Int
        public var minutes: Int
        public var seconds: Int
        public var milliseconds: Int
        /// 0 is Sunday.
        public var day: Int
    }

    static let msPerDay = 86_400_000.0

    /// Minutes to add to local time to get UTC, as `getTimezoneOffset()`.
    public func timezoneOffset(_ t: Double) -> Double {
        -Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: t / 1000))) / 60
    }

    func offsetMs(_ t: Double) -> Double {
        Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: t / 1000))) * 1000
    }

    static func daysFromCivil(_ y: Int, _ m: Int, _ d: Int) -> Int {
        // m is 1...12 here.
        let y = m <= 2 ? y - 1 : y
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ z: Int) -> (Int, Int, Int) {
        let z = z + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }

    static func fields(utc t: Double) -> Fields {
        // (No moment at all, or one beyond the range of a date, ±8.64e15 ms: the fields of the beginning of the count, not a trap.)
        let t = t.isFinite && abs(t) <= 8.64e15 ? t : 0
        let days = (t / msPerDay).rounded(.down)
        var rest = Int(t - days * msPerDay)
        let (y, m, d) = civilFromDays(Int(days))
        let ms = rest % 1000; rest /= 1000
        let s = rest % 60; rest /= 60
        let mi = rest % 60; rest /= 60
        let weekday = ((Int(days) % 7) + 11) % 7
        return Fields(year: y, month: m - 1, date: d, hours: rest, minutes: mi, seconds: s, milliseconds: ms, day: weekday)
    }

    /// `Date.UTC(year, month, …)`: every field may be out of its range and carries over.
    public static func utc(_ year: Int, _ month: Int, _ date: Int = 1, _ hours: Int = 0, _ minutes: Int = 0, _ seconds: Int = 0, _ milliseconds: Int = 0) -> Double {
        let y = year + Int((Double(month) / 12).rounded(.down))
        let m = ((month % 12) + 12) % 12
        let days = daysFromCivil(y, m + 1, 1) + date - 1
        return Double(days) * msPerDay + Double(hours) * 3_600_000 + Double(minutes) * 60_000 + Double(seconds) * 1000 + Double(milliseconds)
    }

    /// The local fields of a time.
    public func fields(_ t: Double) -> Fields {
        JSDate.fields(utc: t + offsetMs(t))
    }

    /// `new Date(year, month, date, hours, minutes, seconds, milliseconds)` in local time.
    public func make(_ year: Int, _ month: Int, _ date: Int = 1, _ hours: Int = 0, _ minutes: Int = 0, _ seconds: Int = 0, _ milliseconds: Int = 0) -> Double {
        fromLocal(JSDate.utc(year, month, date, hours, minutes, seconds, milliseconds))
    }

    /// A local time written as if it were UTC, to the time it names. Where the clocks are put
    /// forward the hour that does not exist is read with the offset before the change; where
    /// they are put back the first of the two hours is meant.
    func fromLocal(_ local: Double) -> Double {
        let before = offsetMs(local - JSDate.msPerDay), after = offsetMs(local + JSDate.msPerDay)
        let a = local - before
        if before == after { return a }
        let b = local - after
        let aValid = offsetMs(a) == before, bValid = offsetMs(b) == after
        if aValid, bValid { return min(a, b) }
        if bValid { return b }
        return a
    }

    // The setters d3-time uses, as functions from a time to a time.

    /// `setHours(0, 0, 0, 0)`.
    public func startOfDay(_ t: Double) -> Double {
        let f = fields(t)
        return make(f.year, f.month, f.date)
    }

    /// `setDate(getDate() + days)`.
    public func addDays(_ t: Double, _ days: Int) -> Double {
        let f = fields(t)
        return make(f.year, f.month, f.date + days, f.hours, f.minutes, f.seconds, f.milliseconds)
    }

    /// `setMonth(getMonth() + months)`.
    public func addMonths(_ t: Double, _ months: Int) -> Double {
        let f = fields(t)
        return make(f.year, f.month + months, f.date, f.hours, f.minutes, f.seconds, f.milliseconds)
    }

    /// Reads what `Date.parse` reads of the ISO forms: a date alone is midnight UTC, a date
    /// with a time and no zone is local time, "Z" or an offset is taken as written. Also
    /// "YYYY-MM-DD hh:mm:ss" with a space, which is how DuckDB writes a timestamp (local).
    public func parse(_ text: String) -> Double? {
        let s = Array(text.utf8)
        var i = 0
        func number(_ count: Int) -> Int? {
            guard i + count <= s.count else { return nil }
            var v = 0
            for k in 0..<count {
                let c = s[i + k]
                guard c >= 48, c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            i += count
            return v
        }
        func eat(_ c: UInt8) -> Bool {
            if i < s.count, s[i] == c { i += 1; return true }
            return false
        }
        var negative = false
        if eat(45) { negative = true }
        guard var year = number(4) else { return nil }
        if negative { year = -year }
        var month = 1, day = 1
        if eat(45) {
            guard let m = number(2), (1...12).contains(m) else { return nil }
            month = m
            if eat(45) {
                guard let d = number(2), (1...31).contains(d) else { return nil }
                day = d
            }
        }
        if i == s.count { return JSDate.utc(year, month - 1, day) }
        guard eat(84) || eat(32) else { return nil }
        guard let h = number(2), h <= 24, eat(58), let mi = number(2), mi < 60 else { return nil }
        var sec = 0, ms = 0
        if eat(58) {
            guard let v = number(2), v < 60 else { return nil }
            sec = v
            if eat(46) {
                var digits = 0, value = 0
                while i < s.count, s[i] >= 48, s[i] <= 57 {
                    if digits < 3 { value = value * 10 + Int(s[i] - 48); digits += 1 }
                    i += 1
                }
                guard digits > 0 else { return nil }
                while digits < 3 { value *= 10; digits += 1 }
                ms = value
            }
        }
        let local = JSDate.utc(year, month - 1, day, h, mi, sec, ms)
        if i == s.count { return fromLocal(local) }
        if eat(90) { return i == s.count ? local : nil }
        let sign: Double
        if eat(43) { sign = 1 } else if eat(45) { sign = -1 } else { return nil }
        guard let oh = number(2) else { return nil }
        var om = 0
        if i < s.count {
            _ = eat(58)
            guard let v = number(2) else { return nil }
            om = v
        }
        guard i == s.count else { return nil }
        return local - sign * Double(oh * 60 + om) * 60_000
    }
}
