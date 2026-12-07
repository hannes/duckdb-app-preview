// QA: drives one running app by its process id and reads back what it shows. It only posts
// keyboard and mouse events to that process (CGEventPostToPid: the app need not be in front and
// no other app receives anything), reads that process's accessibility tree, and lists its
// windows. It links nothing of the app.
//
//   drive <pid> windows                         id, layer, bounds and title of the app's windows
//   drive <pid> key <name|code> [cmd,shift,alt,ctrl]   return, tab, esc, space, delete, up, down, left, right, pageup, pagedown, home, end, or a letter
//   drive <pid> type <text> [delay-ms]          the text as key events, one per character
//   drive <pid> click <x> <y> [count] [right] [shift|cmd|alt]   screen coordinates (points, origin top left)
//   drive <pid> drag <x1> <y1> <x2> <y2> [steps]
//   drive <pid> scroll <x> <y> <dy> [dx] [count]
//   drive <pid> tree [depth] [window-index]     the accessibility tree: role, title/description/value, frame
//   drive <pid> find <text>                     elements whose title, description, value or identifier contains the text
//   drive <pid> press <text> [nth]              AXPress on the nth (from 0) element that `find` gives
//   drive <pid> menu <Top> <Item> [<Sub item>]  chooses a menu item by its titles
//   drive <pid> menus                           every menu item with its shortcut and whether it is enabled
//   drive <pid> focus                           the element that has the keyboard focus
//   drive <pid> value <text> [nth]              the whole AXValue of an element
//   drive <pid> activate                        brings the app to the front
import AppKit
import ApplicationServices

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2, let pid = pid_t(arguments[0]) else {
    FileHandle.standardError.write(Data("usage: drive <pid> <command> ...\n".utf8))
    exit(2)
}
let command = arguments[1]
let rest = Array(arguments.dropFirst(2))
let source = CGEventSource(stateID: .combinedSessionState)

func flags(_ text: String?) -> CGEventFlags {
    var out: CGEventFlags = []
    for word in (text ?? "").split(separator: ",") {
        switch word {
        case "cmd": out.insert(.maskCommand)
        case "shift": out.insert(.maskShift)
        case "alt", "opt": out.insert(.maskAlternate)
        case "ctrl": out.insert(.maskControl)
        default: break
        }
    }
    return out
}

let keyCodes: [String: CGKeyCode] = [
    "return": 36, "tab": 48, "space": 49, "delete": 51, "esc": 53, "forwarddelete": 117, "left": 123, "right": 124, "down": 125, "up": 126,
    "pageup": 116, "pagedown": 121, "home": 115, "end": 119, "f1": 122,
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
    "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
]

func postKey(_ code: CGKeyCode, _ modifiers: CGEventFlags, text: String? = nil) {
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
        event.flags = modifiers
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.postToPid(pid)
        usleep(4_000)
    }
}

func postMouse(_ type: CGEventType, _ point: CGPoint, button: CGMouseButton = .left, clicks: Int = 1, modifiers: CGEventFlags = []) {
    guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
    event.flags = modifiers
    event.postToPid(pid)
}

// MARK: accessibility

let app = AXUIElementCreateApplication(pid)

func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func children(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}
func text(_ element: AXUIElement, _ name: String) -> String? {
    guard let value = attribute(element, name) else { return nil }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}
func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero, extent = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: point, size: extent)
}
func describe(_ element: AXUIElement, full: Bool = false) -> String {
    var parts = [text(element, kAXRoleAttribute) ?? "?"]
    if let subrole = text(element, kAXSubroleAttribute) { parts[0] += "/" + subrole }
    for (label, name) in [("title", kAXTitleAttribute), ("desc", kAXDescriptionAttribute), ("value", kAXValueAttribute), ("id", kAXIdentifierAttribute), ("help", kAXHelpAttribute)] {
        if let value = text(element, name), !value.isEmpty {
            let shown = full ? value : String(value.prefix(70)).replacingOccurrences(of: "\n", with: "⏎")
            parts.append("\(label)=\"\(shown)\"")
        }
    }
    if let enabled = attribute(element, kAXEnabledAttribute) as? Bool, !enabled { parts.append("disabled") }
    if let focused = attribute(element, kAXFocusedAttribute) as? Bool, focused { parts.append("FOCUSED") }
    if let rect = frame(element) { parts.append("[\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))]") }
    return parts.joined(separator: " ")
}
func walk(_ element: AXUIElement, depth: Int, limit: Int, visit: (AXUIElement, Int) -> Bool) {
    guard visit(element, depth), depth < limit else { return }
    for child in children(element) { walk(child, depth: depth + 1, limit: limit, visit: visit) }
}
func matches(_ element: AXUIElement, _ needle: String) -> Bool {
    for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute, kAXHelpAttribute] {
        if let value = text(element, name), value.localizedCaseInsensitiveContains(needle) { return true }
    }
    return false
}
func find(_ needle: String) -> [AXUIElement] {
    var found: [AXUIElement] = []
    for window in (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
        walk(window, depth: 0, limit: 40) { element, _ in
            if matches(element, needle) { found.append(element) }
            return true
        }
    }
    return found
}

switch command {
case "windows":
    let list = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
    for window in list where (window[kCGWindowOwnerPID as String] as? pid_t) == pid {
        let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        let onScreen = (window[kCGWindowIsOnscreen as String] as? Bool) ?? false
        print("\(window[kCGWindowNumber as String] ?? 0) layer=\(window[kCGWindowLayer as String] ?? 0) onscreen=\(onScreen) x=\(Int(bounds["X"] ?? 0)) y=\(Int(bounds["Y"] ?? 0)) w=\(Int(bounds["Width"] ?? 0)) h=\(Int(bounds["Height"] ?? 0)) title=\"\(window[kCGWindowName as String] ?? "")\"")
    }
case "key":
    guard let name = rest.first else { exit(2) }
    let code = keyCodes[name.lowercased()] ?? CGKeyCode(name) ?? 0
    postKey(code, flags(rest.count > 1 ? rest[1] : nil))
case "type":
    guard let string = rest.first else { exit(2) }
    let delay = useconds_t((rest.count > 1 ? Int(rest[1]) ?? 0 : 0) * 1000)
    for character in string {
        if character == "\n" { postKey(36, []) } else if character == "\t" { postKey(48, []) } else { postKey(0, [], text: String(character)) }
        if delay > 0 { usleep(delay) }
    }
case "click":
    guard rest.count >= 2, let x = Double(rest[0]), let y = Double(rest[1]) else { exit(2) }
    let count = rest.count > 2 ? Int(rest[2]) ?? 1 : 1
    let right = rest.contains("right")
    let modifiers = flags(rest.dropFirst(2).joined(separator: ","))
    let point = CGPoint(x: x, y: y)
    postMouse(.mouseMoved, point)
    usleep(20_000)
    for click in 1...max(1, count) {
        postMouse(right ? .rightMouseDown : .leftMouseDown, point, button: right ? .right : .left, clicks: click, modifiers: modifiers)
        usleep(15_000)
        postMouse(right ? .rightMouseUp : .leftMouseUp, point, button: right ? .right : .left, clicks: click, modifiers: modifiers)
        usleep(40_000)
    }
case "drag":
    guard rest.count >= 4, let x1 = Double(rest[0]), let y1 = Double(rest[1]), let x2 = Double(rest[2]), let y2 = Double(rest[3]) else { exit(2) }
    let steps = rest.count > 4 ? Int(rest[4]) ?? 20 : 20
    postMouse(.mouseMoved, CGPoint(x: x1, y: y1))
    usleep(20_000)
    postMouse(.leftMouseDown, CGPoint(x: x1, y: y1))
    for step in 1...max(1, steps) {
        let t = Double(step) / Double(max(1, steps))
        usleep(12_000)
        postMouse(.leftMouseDragged, CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t))
    }
    usleep(20_000)
    postMouse(.leftMouseUp, CGPoint(x: x2, y: y2))
case "scroll":
    guard rest.count >= 3, let x = Double(rest[0]), let y = Double(rest[1]), let dy = Int32(rest[2]) else { exit(2) }
    let dx = rest.count > 3 ? Int32(rest[3]) ?? 0 : 0
    let count = rest.count > 4 ? Int(rest[4]) ?? 1 : 1
    for _ in 0..<count {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { continue }
        event.location = CGPoint(x: x, y: y)
        event.postToPid(pid)
        usleep(8_000)
    }
case "tree":
    let limit = rest.first.flatMap { Int($0) } ?? 12
    let windows = (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    let only = rest.count > 1 ? Int(rest[1]) : nil
    for (index, window) in windows.enumerated() where only == nil || only == index {
        walk(window, depth: 0, limit: limit) { element, depth in
            print(String(repeating: "  ", count: depth) + describe(element))
            return true
        }
    }
case "find":
    for (index, element) in find(rest.first ?? "").enumerated() { print("\(index): \(describe(element))") }
case "value":
    let found = find(rest.first ?? "")
    let index = rest.count > 1 ? Int(rest[1]) ?? 0 : 0
    guard found.indices.contains(index) else { print("not found"); exit(1) }
    print(text(found[index], kAXValueAttribute) ?? "")
case "press":
    let found = find(rest.first ?? "")
    let index = rest.count > 1 ? Int(rest[1]) ?? 0 : 0
    guard found.indices.contains(index) else { print("not found"); exit(1) }
    let result = AXUIElementPerformAction(found[index], kAXPressAction as CFString)
    print(result == .success ? "pressed \(describe(found[index]))" : "press failed (\(result.rawValue)) on \(describe(found[index]))")
case "focus":
    if let focused = attribute(app, kAXFocusedUIElementAttribute) { print(describe(focused as! AXUIElement)) } else { print("none") }
case "menus":
    guard let bar = attribute(app, kAXMenuBarAttribute) else { print("no menu bar"); exit(1) }
    func list(_ element: AXUIElement, _ path: [String]) {
        for child in children(element) {
            let role = text(child, kAXRoleAttribute) ?? ""
            let title = text(child, kAXTitleAttribute) ?? ""
            if role == "AXMenuItem" || role == "AXMenuBarItem" {
                let sub = children(child)
                if sub.isEmpty {
                    if title.isEmpty { continue }
                    let enabled = (attribute(child, kAXEnabledAttribute) as? Bool) ?? true
                    let key = text(child, kAXMenuItemCmdCharAttribute) ?? ""
                    let modifiers = (attribute(child, kAXMenuItemCmdModifiersAttribute) as? Int) ?? 0
                    var shortcut = ""
                    if !key.isEmpty {
                        if modifiers & 4 != 0 { shortcut += "⌃" }
                        if modifiers & 2 != 0 { shortcut += "⌥" }
                        if modifiers & 1 != 0 { shortcut += "⇧" }
                        if modifiers & 8 == 0 { shortcut += "⌘" }
                        shortcut += key
                    }
                    print((path + [title]).joined(separator: " > ") + (shortcut.isEmpty ? "" : "  [\(shortcut)]") + (enabled ? "" : "  (disabled)"))
                } else {
                    list(child, path + [title])
                }
            } else {
                list(child, path)
            }
        }
    }
    list(bar as! AXUIElement, [])
case "menu":
    guard let bar = attribute(app, kAXMenuBarAttribute) else { print("no menu bar"); exit(1) }
    var current = bar as! AXUIElement
    for (level, title) in rest.enumerated() {
        var next: AXUIElement?
        func search(_ element: AXUIElement, depth: Int) {
            for child in children(element) where next == nil {
                let role = text(child, kAXRoleAttribute) ?? ""
                if (role == "AXMenuItem" || role == "AXMenuBarItem"), text(child, kAXTitleAttribute) == title { next = child; return }
                if role == "AXMenu" || depth < 1 { search(child, depth: depth + 1) }
            }
        }
        search(current, depth: 0)
        guard let found = next else { print("no menu item \"\(title)\" at level \(level)"); exit(1) }
        current = found
    }
    let enabled = (attribute(current, kAXEnabledAttribute) as? Bool) ?? true
    guard enabled else { print("disabled: \(rest.joined(separator: " > "))"); exit(3) }
    let result = AXUIElementPerformAction(current, kAXPressAction as CFString)
    print(result == .success ? "chose \(rest.joined(separator: " > "))" : "failed (\(result.rawValue))")
case "activate":
    NSRunningApplication(processIdentifier: pid)?.activate(options: [])
default:
    FileHandle.standardError.write(Data("unknown command \(command)\n".utf8))
    exit(2)
}
