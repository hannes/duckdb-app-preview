// Ported from Vega 6.4.0 (BSD-3-Clause, Copyright 2015-2025 University of Washington Interactive
// Data Lab): packages/vega-time/src/units.js, floor.js, interval.js, util.js and
// packages/vega-format/src/time.js (the multi-format). Local time; ISO weeks and the day of the
// year are left out.
import Foundation

public enum TimeUnitPart: String, CaseIterable, Sendable {
    case year, quarter, month, week, date, day, hours, minutes, seconds, milliseconds
}

public struct VegaTime: Sendable {
    public var date: JSDate
    public init(_ date: JSDate = JSDate()) { self.date = date }

    var d3: D3Time { D3Time(date) }

    /// vega-time's `timeInterval(unit)`.
    public func interval(_ unit: TimeUnitPart) -> TimeInterval {
        switch unit {
        case .year: return d3.year
        case .quarter: return d3.month.every(3)!
        case .month: return d3.month
        case .week: return d3.week
        case .date, .day: return d3.day
        case .hours: return d3.hour
        case .minutes: return d3.minute
        case .seconds: return d3.second
        case .milliseconds: return d3.millisecond
        }
    }

    func weekNumber(_ t: Double) -> Int {
        d3.week.count(date.make(date.fields(t).year, 0, 1) - 1, t)
    }

    /// The weekday of January 1st.
    func firstDay(_ year: Int) -> Int { date.fields(date.make(year, 0, 1)).day }

    /// `timeFloor(units)`: a time cut down to the given units; the units left out take fixed
    /// values (the year 2012, January, the 1st, midnight), so that "month" of any year is a
    /// time in 2012.
    public func floor(_ units: [TimeUnitPart]) -> @Sendable (Double) -> Double {
        let u = Set(units)
        let me = self
        @Sendable func weekday(_ week: Int, _ day: Int, _ firstDay: Int) -> Int { day + week * 7 - (firstDay + 6) % 7 }
        return { t in
            let f = me.date.fields(t)
            let year = u.contains(.year) ? f.year : 2012
            let month = u.contains(.month) ? f.month : u.contains(.quarter) ? 3 * (f.month / 3) : 0
            let day: Int
            if u.contains(.week), u.contains(.day) { day = weekday(me.weekNumber(t), f.day, me.firstDay(year)) }
            else if u.contains(.week) { day = weekday(me.weekNumber(t), 0, me.firstDay(year)) }
            else if u.contains(.day) { day = weekday(1, f.day, me.firstDay(year)) }
            else if u.contains(.date) { day = f.date }
            else { day = 1 }
            return me.date.make(year, month, day,
                                u.contains(.hours) ? f.hours : 0, u.contains(.minutes) ? f.minutes : 0,
                                u.contains(.seconds) ? f.seconds : 0, u.contains(.milliseconds) ? f.milliseconds : 0)
        }
    }

    static let defaultSpecifiers: [String: String] = [
        "year": "%Y ", "quarter": "Q%q ", "month": "%b ", "date": "%d ", "week": "W%U ", "day": "%a ",
        "hours": "%H:00", "minutes": "00:%M", "seconds": ":%S", "milliseconds": ".%L",
        "year-month": "%Y-%m ", "year-month-date": "%Y-%m-%d ", "hours-minutes": "%H:%M",
    ]

    /// `timeUnitSpecifier(units, specifiers)`: the format of a time cut to `units`.
    public static func specifier(_ units: [TimeUnitPart], _ specifiers: [String: String] = [:]) -> String {
        let s = defaultSpecifiers.merging(specifiers) { _, new in new }
        let order = TimeUnitPart.allCases
        let u = units.sorted { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        var out = "", start = 0
        while start < u.count {
            var end = u.count
            var found = false
            while end > start {
                let key = u[start..<end].map(\.rawValue).joined(separator: "-")
                if let f = s[key] { out += f; start = end; found = true; break }
                end -= 1
            }
            if !found { start += 1 }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// vega-format's `timeMultiFormat`: a time is written by the smallest unit it is not at the
    /// beginning of ("2024" at a new year, "March" at a new month, "Tue 05" on other days).
    public func multiFormat(_ spec: [String: String] = [:]) -> @Sendable (Double) -> String {
        let f = D3TimeFormat(date)
        let me = self
        let L = spec["milliseconds"] ?? ".%L", S = spec["seconds"] ?? ":%S", M = spec["minutes"] ?? "%I:%M",
            H = spec["hours"] ?? "%I %p", d = spec["date"] ?? spec["day"] ?? "%a %d", w = spec["week"] ?? "%b %d",
            m = spec["month"] ?? "%B", q = spec["quarter"] ?? "%B", y = spec["year"] ?? "%Y"
        return { t in
            let specifier: String
            if me.interval(.seconds).floor(t) < t { specifier = L }
            else if me.interval(.minutes).floor(t) < t { specifier = S }
            else if me.interval(.hours).floor(t) < t { specifier = M }
            else if me.interval(.date).floor(t) < t { specifier = H }
            else if me.interval(.month).floor(t) < t { specifier = me.interval(.week).floor(t) < t ? d : w }
            else if me.interval(.year).floor(t) < t { specifier = me.interval(.quarter).floor(t) < t ? m : q }
            else { specifier = y }
            return f.string(t, specifier)
        }
    }
}

// Ported from Vega 6.4.0: packages/vega-format/src/number.js.
public enum VegaFormat {
    static func trimZeroes(_ numberFormat: @escaping (Double) -> String) -> (Double) -> String {
        return { x in
            let str = Array(numberFormat(x))
            guard let dec = str.firstIndex(of: ".") else { return String(str) }
            // The place after the last digit of the fraction (or where the exponent begins).
            var idx: Int
            if let e = str.lastIndex(of: "e"), e > 0 { idx = e } else {
                idx = str.count
                var i = str.count - 1
                while i > dec {
                    if str[i].isASCII, str[i].isNumber { idx = i + 1; break }
                    i -= 1
                }
            }
            let end = idx < str.count ? String(str[idx...]) : ""
            idx -= 1
            while idx > dec {
                if str[idx] != "0" { idx += 1; break }
                idx -= 1
            }
            return String(str[..<idx]) + end
        }
    }

    /// `locale.formatFloat(spec)`: without a precision, twelve digits with the zeros at the end dropped.
    public static func formatFloat(_ specifier: String?) -> ((Double) -> String)? {
        guard var s = FormatSpecifier(specifier ?? ",") else { return nil }
        guard s.precision == nil else { return D3Format.format(s) }
        s.precision = 12
        if s.type == "%" { s.precision = 10 }
        if s.type == "e" { s.precision = 11 }
        return trimZeroes(D3Format.format(s))
    }

    /// `locale.formatSpan(start, stop, count, specifier)`: the format of ticks from `start` to
    /// `stop`, with as many digits as their step needs.
    public static func formatSpan(_ start: Double, _ stop: Double, _ count: Double, _ specifier: String?) -> ((Double) -> String)? {
        guard var s = FormatSpecifier(specifier ?? ",f") else { return nil }
        let step = D3Array.tickStep(start, stop, count)
        let value = max(abs(start), abs(stop))
        if s.precision == nil {
            switch s.type {
            case "s":
                let p = D3Format.precisionPrefix(step, value)
                if !p.isNaN { s.precision = Int(p) }
                return D3Format.formatPrefix(s, value)
            case "", "e", "g", "p", "r":
                let p = D3Format.precisionRound(step, value)
                if !p.isNaN { s.precision = Int(p) - (s.type == "e" ? 1 : 0) }
            case "f", "%":
                let p = D3Format.precisionFixed(step)
                if !p.isNaN { s.precision = Int(p) - (s.type == "%" ? 2 : 0) }
            default: break
            }
        }
        return D3Format.format(s)
    }
}
