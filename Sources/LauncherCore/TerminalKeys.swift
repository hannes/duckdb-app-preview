// Keys of the Terminal whose bytes the terminal view does not get right by itself.
import Foundation

public enum TerminalKeys {
    /// What a key press is for the program, where the view's own answer is not it; `nil`: the view's.
    ///
    /// - Option. The view sends Escape and the key's letter for every key pressed with Option (Meta, for moving by
    ///   words). On many keyboards Option is also how the brackets, the braces, the bar, the backslash, the at
    ///   sign and the tilde are typed: those could not be typed at all. A key that gives a printing ASCII
    ///   character with Option is that character; every other stays Meta.
    /// - Home and End. The view passes them to the system's key bindings, which scroll a document: the program
    ///   never got them. They are the beginning and the end of the line.
    /// - Page Up and Page Down scroll the lines above the screen, which is the view's doing; on the alternate
    ///   screen there are none, and the keys are the program's (a pager).
    public static func bytes(characters: String?, charactersIgnoringModifiers: String?, option: Bool, control: Bool, command: Bool, shift: Bool,
                             applicationCursor: Bool, alternateScreen: Bool) -> [UInt8]? {
        guard !command, !control else { return nil }
        if option {
            guard let characters, characters != charactersIgnoringModifiers, characters.unicodeScalars.count == 1,
                  let scalar = characters.unicodeScalars.first, scalar.value > 0x20, scalar.value < 0x7f else { return nil }
            return [UInt8(scalar.value)]
        }
        guard !shift, let key = charactersIgnoringModifiers?.unicodeScalars.first?.value else { return nil }
        let escape: UInt8 = 0x1b
        switch key {
        case 0xF729: return [escape] + Array((applicationCursor ? "OH" : "[H").utf8)          // Home
        case 0xF72B: return [escape] + Array((applicationCursor ? "OF" : "[F").utf8)          // End
        case 0xF72C: return alternateScreen ? [escape] + Array("[5~".utf8) : nil              // Page Up
        case 0xF72D: return alternateScreen ? [escape] + Array("[6~".utf8) : nil              // Page Down
        default: return nil
        }
    }
}
