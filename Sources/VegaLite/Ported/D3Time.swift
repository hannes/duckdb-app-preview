// Ported from d3-time 3.1.0 (ISC, Copyright 2010-2022 Mike Bostock): src/interval.js,
// millisecond.js, second.js, minute.js, hour.js, day.js, week.js, month.js, year.js, ticks.js,
// duration.js. Local time only (the UTC intervals are the same code with a UTC `JSDate`).
import Foundation

/// d3's `timeInterval`: a unit of the calendar that times can be floored to and stepped by.
public struct TimeInterval: Sendable {
    public var floor: @Sendable (Double) -> Double
    public var offset: @Sendable (Double, Int) -> Double
    var counter: (@Sendable (Double, Double) -> Double)?
    var field: (@Sendable (Double) -> Int)?

    public func ceil(_ date: Double) -> Double {
        floor(offset(floor(date - 1), 1))
    }

    public func range(_ start: Double, _ stop: Double, step: Int = 1) -> [Double] {
        var out: [Double] = []
        var start = ceil(start)
        guard start < stop, step > 0 else { return out }
        var previous: Double
        repeat {
            previous = start
            out.append(previous)
            start = floor(offset(start, step))
        } while previous < start && start < stop
        return out
    }

    public func count(_ start: Double, _ end: Double) -> Int {
        guard let counter else { return 0 }
        return Int(counter(floor(start), floor(end)).rounded(.down))
    }

    func filter(_ test: @escaping @Sendable (Double) -> Bool) -> TimeInterval {
        let floor = self.floor, offset = self.offset
        return TimeInterval(floor: { date in
            var d = floor(date)
            while !test(d) { d = floor(d - 1) }
            return d
        }, offset: { date, step in
            var d = date, step = step
            if step < 0 {
                while step < 0 { step += 1; repeat { d = offset(d, -1) } while !test(d) }
            } else {
                while step > 0 { step -= 1; repeat { d = offset(d, 1) } while !test(d) }
            }
            return d
        })
    }

    public func every(_ step: Int) -> TimeInterval? {
        guard step > 0, counter != nil else { return nil }
        if step == 1 { return self }
        if let field { return filter { field($0) % step == 0 } }
        let me = self
        return filter { me.count(0, $0) % step == 0 }
    }
}

public struct D3Time: Sendable {
    public var date: JSDate
    public init(_ date: JSDate = JSDate()) { self.date = date }

    static let durationSecond = 1000.0
    static let durationMinute = durationSecond * 60
    static let durationHour = durationMinute * 60
    static let durationDay = durationHour * 24
    static let durationWeek = durationDay * 7
    static let durationMonth = durationDay * 30
    static let durationYear = durationDay * 365

    public var millisecond: TimeInterval {
        TimeInterval(floor: { $0 }, offset: { $0 + Double($1) }, counter: { $1 - $0 })
    }

    func milliseconds(every k: Double) -> TimeInterval? {
        let k = k.rounded(.down)
        guard k.isFinite, k > 0 else { return nil }
        if k == 1 { return millisecond }
        return TimeInterval(floor: { ($0 / k).rounded(.down) * k }, offset: { $0 + Double($1) * k }, counter: { ($1 - $0) / k })
    }

    public var second: TimeInterval {
        TimeInterval(floor: { $0 - JSDate.fields(utc: $0).milliseconds.double },
                     offset: { $0 + Double($1) * D3Time.durationSecond },
                     counter: { ($1 - $0) / D3Time.durationSecond },
                     field: { JSDate.fields(utc: $0).seconds })
    }

    public var minute: TimeInterval {
        let d = date
        return TimeInterval(floor: { let f = JSDate.fields(utc: $0); return $0 - f.milliseconds.double - f.seconds.double * D3Time.durationSecond },
                            offset: { $0 + Double($1) * D3Time.durationMinute },
                            counter: { ($1 - $0) / D3Time.durationMinute },
                            field: { d.fields($0).minutes })
    }

    public var hour: TimeInterval {
        let d = date
        return TimeInterval(floor: { let f = d.fields($0); return $0 - f.milliseconds.double - f.seconds.double * D3Time.durationSecond - f.minutes.double * D3Time.durationMinute },
                            offset: { $0 + Double($1) * D3Time.durationHour },
                            counter: { ($1 - $0) / D3Time.durationHour },
                            field: { d.fields($0).hours })
    }

    public var day: TimeInterval {
        let d = date
        return TimeInterval(floor: { d.startOfDay($0) },
                            offset: { d.addDays($0, $1) },
                            counter: { ($1 - $0 - (d.timezoneOffset($1) - d.timezoneOffset($0)) * D3Time.durationMinute) / D3Time.durationDay },
                            field: { d.fields($0).date - 1 })
    }

    /// The week that begins on weekday `i` (0 is Sunday).
    public func weekday(_ i: Int) -> TimeInterval {
        let d = date
        return TimeInterval(floor: { t in
            let f = d.fields(t)
            return d.make(f.year, f.month, f.date - (f.day + 7 - i) % 7)
        }, offset: { d.addDays($0, $1 * 7) },
           counter: { ($1 - $0 - (d.timezoneOffset($1) - d.timezoneOffset($0)) * D3Time.durationMinute) / D3Time.durationWeek })
    }

    public var week: TimeInterval { weekday(0) }
    public var monday: TimeInterval { weekday(1) }

    public var month: TimeInterval {
        let d = date
        return TimeInterval(floor: { let f = d.fields($0); return d.make(f.year, f.month, 1) },
                            offset: { d.addMonths($0, $1) },
                            counter: { let a = d.fields($0), b = d.fields($1); return Double(b.month - a.month + (b.year - a.year) * 12) },
                            field: { d.fields($0).month })
    }

    public var year: TimeInterval {
        let d = date
        return TimeInterval(floor: { d.make(d.fields($0).year, 0, 1) },
                            offset: { let f = d.fields($0); return d.make(f.year + $1, f.month, f.date, f.hours, f.minutes, f.seconds, f.milliseconds) },
                            counter: { Double(d.fields($1).year - d.fields($0).year) },
                            field: { d.fields($0).year })
    }

    func years(every k: Double) -> TimeInterval? {
        // (No ticks asked for gives a step that is no number.)
        guard k.isFinite, abs(k) < 1e9 else { return nil }
        let k = Int(k.rounded(.down))
        guard k > 0 else { return nil }
        if k == 1 { return year }
        let d = date
        return TimeInterval(floor: { d.make(Int((Double(d.fields($0).year) / Double(k)).rounded(.down)) * k, 0, 1) },
                            offset: { let f = d.fields($0); return d.make(f.year + $1 * k, f.month, f.date, f.hours, f.minutes, f.seconds, f.milliseconds) })
    }

    /// The interval a time scale's ticks are made with for about `count` of them (ticks.js).
    public func tickInterval(_ start: Double, _ stop: Double, _ count: Double) -> TimeInterval? {
        let table: [(TimeInterval, Int, Double)] = [
            (second, 1, D3Time.durationSecond), (second, 5, 5 * D3Time.durationSecond), (second, 15, 15 * D3Time.durationSecond), (second, 30, 30 * D3Time.durationSecond),
            (minute, 1, D3Time.durationMinute), (minute, 5, 5 * D3Time.durationMinute), (minute, 15, 15 * D3Time.durationMinute), (minute, 30, 30 * D3Time.durationMinute),
            (hour, 1, D3Time.durationHour), (hour, 3, 3 * D3Time.durationHour), (hour, 6, 6 * D3Time.durationHour), (hour, 12, 12 * D3Time.durationHour),
            (day, 1, D3Time.durationDay), (day, 2, 2 * D3Time.durationDay), (week, 1, D3Time.durationWeek),
            (month, 1, D3Time.durationMonth), (month, 3, 3 * D3Time.durationMonth), (year, 1, D3Time.durationYear),
        ]
        guard count > 0 else { return nil }
        let target = abs(stop - start) / count
        // bisector(step).right
        var i = 0
        while i < table.count, table[i].2 <= target { i += 1 }
        if i == table.count { return years(every: D3Array.tickStep(start / D3Time.durationYear, stop / D3Time.durationYear, count)) }
        if i == 0 { return milliseconds(every: max(D3Array.tickStep(start, stop, count), 1)) }
        let (t, step, _) = table[target / table[i - 1].2 < table[i].2 / target ? i - 1 : i]
        return t.every(step)
    }

    public func ticks(_ start: Double, _ stop: Double, _ count: Double) -> [Double] {
        let reverse = stop < start
        let (a, b) = reverse ? (stop, start) : (start, stop)
        let out = tickInterval(a, b, count)?.range(a, b + 1) ?? []
        return reverse ? out.reversed() : out
    }

    public func ticks(_ start: Double, _ stop: Double, interval: TimeInterval) -> [Double] {
        let reverse = stop < start
        let (a, b) = reverse ? (stop, start) : (start, stop)
        let out = interval.range(a, b + 1)
        return reverse ? out.reversed() : out
    }
}

extension Int {
    var double: Double { Double(self) }
}
