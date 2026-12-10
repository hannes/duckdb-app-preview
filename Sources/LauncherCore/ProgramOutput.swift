// What a program prints, on its way to the window: everything, except requests to change
// the window's colours.
//
// A terminal lets a program set its colours (OSC 4: one of the 256, OSC 10, 11, 12 and so
// on: text, background, cursor; OSC 104, 110...: back to the terminal's defaults). The app
// sets the colours of its windows itself, DuckDB's for light and dark, and DuckDB's shell
// never sets any: it only asks for the background colour (OSC 11 with a question mark),
// which is answered as before. What a program prints is also what a query result or a file
// contains, and such text could turn a window white on white until the appearance next
// changed. So those requests are taken out here,
// before the terminal emulation sees them; questions pass.
//
// A sequence may arrive in pieces: an unfinished one is kept until the rest is there (or
// let through as it is once it is longer than any colour request is).
import Foundation

public struct ProgramOutput: Sendable {
    /// The end of the last piece, when a sequence was unfinished there.
    private var held: [UInt8] = []
    /// An unfinished sequence longer than this is nothing this filter cares about.
    public static let longestRequest = 1024

    public init() {}

    private static let escape: UInt8 = 0x1b, bell: UInt8 = 0x07

    /// The piece without requests to change colours. Usually the piece itself.
    public mutating func filter(_ piece: [UInt8]) -> [UInt8] {
        if held.isEmpty {
            // Nothing that could be the start of such a request: most pieces.
            var found = false
            var index = 0
            while let escape = piece[index...].firstIndex(of: Self.escape) {
                if escape + 1 >= piece.count || piece[escape + 1] == UInt8(ascii: "]") { found = true; break }
                index = escape + 1
            }
            if !found { return piece }
        }
        let bytes = held + piece
        held = []
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            guard let start = bytes[index...].firstIndex(of: Self.escape) else {
                out.append(contentsOf: bytes[index...])
                break
            }
            out.append(contentsOf: bytes[index..<start])
            guard start + 1 < bytes.count else {
                held = [Self.escape]                       // what follows decides
                break
            }
            guard bytes[start + 1] == UInt8(ascii: "]") else {
                out.append(Self.escape)
                index = start + 1
                continue
            }
            // An OSC: up to BEL or ESC \. Another ESC in it means it was never finished.
            var end: Int?               // the first byte after it
            var unfinished = true
            var look = start + 2
            while look < bytes.count {
                if bytes[look] == Self.bell { end = look + 1; unfinished = false; break }
                if bytes[look] == Self.escape {
                    guard look + 1 < bytes.count else { break }                     // ESC at the very end: wait
                    if bytes[look + 1] == UInt8(ascii: "\\") { end = look + 2 }
                    unfinished = false
                    break
                }
                look += 1
            }
            if unfinished {
                if bytes.count - start > Self.longestRequest {
                    out.append(contentsOf: bytes[start...])
                } else {
                    held = Array(bytes[start...])
                }
                break
            }
            guard let end else {
                // Broken off by another sequence: as it is, and on from that one.
                out.append(contentsOf: bytes[start..<look])
                index = look
                continue
            }
            let terminator = bytes[end - 1] == Self.bell ? 1 : 2
            if !Self.setsAColour(bytes[(start + 2)..<(end - terminator)]) {
                out.append(contentsOf: bytes[start..<end])
            }
            index = end
        }
        return out
    }

    /// Whether the text of an OSC (between `ESC ]` and its end) asks for a colour to be
    /// changed or put back. One that only asks what a colour is does not.
    static func setsAColour(_ text: ArraySlice<UInt8>) -> Bool {
        let parts = text.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, first.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), first.count <= 3,
              let code = Int(String(decoding: first, as: UTF8.self)) else { return false }
        let question = [UInt8(ascii: "?")]
        switch code {
        case 4:
            // number ; colour ; number ; colour ...
            let colours = parts.dropFirst().enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            return colours.contains { !$0.elementsEqual(question) }
        case 10...19:
            return parts.dropFirst().contains { !$0.elementsEqual(question) }
        case 104, 110...119:
            return true
        default:
            return false
        }
    }
}

/// What is pasted into a window, on its way to the program.
public enum Paste {
    /// Line ends as DuckDB's line editor takes them: a text copied from a Windows file has
    /// CR LF, and DuckDB took the CR for the end of the line and the LF for another, empty
    /// one (an empty line after every line). CR LF and a
    /// CR alone become LF, which is what a pasted line end already was.
    /// What the terminal sends for a paste, as the program gets it: plain line ends, and of the text nothing
    /// but text. (The marks the terminal puts around a paste come by themselves and pass.)
    public static func forTheProgram(_ bytes: [UInt8]) -> [UInt8] {
        if bytes == bracketBegin || bytes == bracketEnd { return bytes }
        // An escape character in the text would end the paste where the text says, and what follows would be keys
        // that were typed; a control character is a key as well (Ctrl-C, Ctrl-D). Tabs and line ends are text.
        return withPlainLineEnds(bytes).filter { $0 == 0x09 || $0 == 0x0a || ($0 >= 0x20 && $0 != 0x7f) }
    }
    static let bracketBegin: [UInt8] = [0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e], bracketEnd: [UInt8] = [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]

    public static func withPlainLineEnds(_ bytes: [UInt8]) -> [UInt8] {
        let carriageReturn = UInt8(ascii: "\r"), lineFeed = UInt8(ascii: "\n")
        guard bytes.contains(carriageReturn) else { return bytes }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == carriageReturn {
                out.append(lineFeed)
                if index + 1 < bytes.count, bytes[index + 1] == lineFeed { index += 1 }
            } else {
                out.append(bytes[index])
            }
            index += 1
        }
        return out
    }
}
