// Ported from d3-time-format 4.1.0 (ISC, Copyright 2010-2021 Mike Bostock): src/locale.js (the
// formatting half; parsing is not needed) with the en-US names of src/defaultLocale.js.
import Foundation

public struct D3TimeFormat: Sendable {
    public var date: JSDate
    public init(_ date: JSDate = JSDate()) { self.date = date }

    static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]

    static func pad(_ value: Int, _ fill: Character?, _ width: Int) -> String {
        let sign = value < 0 ? "-" : ""
        let text = String(abs(value))
        guard let fill, text.count < width else { return sign + text }
        return sign + String(repeating: fill, count: width - text.count) + text
    }

    /// `d3.timeFormat(specifier)`: the text of a time (milliseconds since 1970).
    public func format(_ specifier: String) -> @Sendable (Double) -> String {
        let me = self
        return { me.string($0, specifier) }
    }

    public func string(_ t: Double, _ specifier: String) -> String {
        let f = date.fields(t)
        let time = D3Time(date)
        var out = ""
        let s = Array(specifier)
        var i = 0
        while i < s.count {
            guard s[i] == "%", i + 1 < s.count else { out.append(s[i]); i += 1; continue }
            i += 1
            var c = s[i]
            // The padding modifier: "-" none, "_" spaces, "0" zeros; without one, "e" pads with a space.
            var fill: Character? = c == "e" ? " " : "0"
            if c == "-" || c == "_" || c == "0", i + 1 < s.count {
                fill = c == "-" ? nil : c == "_" ? " " : "0"
                i += 1
                c = s[i]
            }
            i += 1
            switch c {
            case "a": out += D3TimeFormat.days[f.day].prefix(3)
            case "A": out += D3TimeFormat.days[f.day]
            case "b": out += D3TimeFormat.months[f.month].prefix(3)
            case "B": out += D3TimeFormat.months[f.month]
            case "c": out += string(t, "%x, %X")
            case "d", "e": out += D3TimeFormat.pad(f.date, fill, 2)
            case "f": out += D3TimeFormat.pad(f.milliseconds, fill, 3) + "000"
            case "g": out += D3TimeFormat.pad(isoYear(t) % 100, fill, 2)
            case "G": out += D3TimeFormat.pad(isoYear(t) % 10000, fill, 4)
            case "H": out += D3TimeFormat.pad(f.hours, fill, 2)
            case "I": out += D3TimeFormat.pad(f.hours % 12 == 0 ? 12 : f.hours % 12, fill, 2)
            case "j": out += D3TimeFormat.pad(1 + time.day.count(time.year.floor(t), t), fill, 3)
            case "L": out += D3TimeFormat.pad(f.milliseconds, fill, 3)
            case "m": out += D3TimeFormat.pad(f.month + 1, fill, 2)
            case "M": out += D3TimeFormat.pad(f.minutes, fill, 2)
            case "p": out += f.hours >= 12 ? "PM" : "AM"
            case "q": out += String(1 + f.month / 3)
            case "Q": out += JSNumber.string(t)
            case "s": out += JSNumber.string((t / 1000).rounded(.down))
            case "S": out += D3TimeFormat.pad(f.seconds, fill, 2)
            case "u": out += String(f.day == 0 ? 7 : f.day)
            case "U": out += D3TimeFormat.pad(time.week.count(time.year.floor(t) - 1, t), fill, 2)
            case "V":
                // The week of the Thursday of this time's week.
                let thursday = f.day >= 4 || f.day == 0 ? time.weekday(4).floor(t) : time.weekday(4).ceil(t)
                let y = time.year.floor(thursday)
                out += D3TimeFormat.pad(time.weekday(4).count(y, thursday) + (date.fields(y).day == 4 ? 1 : 0), fill, 2)
            case "w": out += String(f.day)
            case "W": out += D3TimeFormat.pad(time.monday.count(time.year.floor(t) - 1, t), fill, 2)
            case "x": out += string(t, "%-m/%-d/%Y")
            case "X": out += string(t, "%-I:%M:%S %p")
            case "y": out += D3TimeFormat.pad(f.year % 100, fill, 2)
            case "Y": out += D3TimeFormat.pad(f.year % 10000, fill, 4)
            case "Z":
                var z = Int(date.timezoneOffset(t))
                let sign = z > 0 ? "-" : "+"
                z = abs(z)
                out += sign + D3TimeFormat.pad(z / 60, "0", 2) + D3TimeFormat.pad(z % 60, "0", 2)
            case "%": out += "%"
            default: out.append(c)
            }
        }
        return out
    }

    func isoYear(_ t: Double) -> Int {
        let time = D3Time(date)
        let day = date.fields(t).day
        let thursday = day >= 4 || day == 0 ? time.weekday(4).floor(t) : time.weekday(4).ceil(t)
        return date.fields(thursday).year
    }
}
