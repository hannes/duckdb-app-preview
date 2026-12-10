// What a preview shows where there is little room: the Finder's preview pane (View > Show
// Preview) and the last column of the column view give a preview some 200 points each way,
// where the full layout (a list, a table of columns, a grid of rows) has no room to be read.
// Below a size (PreviewSizing) every preview shows a short overview instead: one line of what
// the file is, and under it a few lines of what is in it (a database's tables with their row
// counts, a data file's columns with their types, a SQL file's first lines), ending in
// "and N more" where not everything fits. The text has the system's small size; it is not
// the full layout made smaller.
//
// The overview is one view that draws its lines itself. It has no table and no scroll view,
// so it needs no rows made for it and shows whole at once, whatever asks for it and however
// (a picture taken of a view that was never on screen has the lines too). Only whole lines
// are drawn, and a line that is too long ends in an ellipsis: nothing is cut through.
//
// Everything that comes from the file is drawn as plain text with a font and a colour.
import AppKit
import SQLPreview

/// Where the short overview takes over from the full layout.
public enum PreviewSizing {
    /// Narrower than this, or lower than `height`, a preview is the short overview. (Where
    /// the full layout of a database still reads well: its list of tables has a third of
    /// the width, and names in it are cut to a few letters below some 480 points; a header
    /// of two lines, the columns and a few rows need some 320.)
    public static let width: CGFloat = 480
    public static let height: CGFloat = 320

    public static func isCompact(_ size: NSSize) -> Bool {
        size.width < width || size.height < height
    }
}

/// The short overview's content.
public struct CompactContent: Equatable {
    public struct Item: Equatable {
        /// A table's or a column's name.
        public var name: String
        /// At the right: a row count, a type.
        public var value: String
        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// "DuckDB database · 2 tables · 1 view"; empty for none.
    public var headline = ""
    public var items: [Item] = []
    /// How many things there are beyond `items` (tables that are not listed, columns that
    /// were not read): they count for "and N more".
    public var unlisted = 0
    /// A SQL file's text, in place of the items.
    public var code: SQLPreviewDocument?
    /// What stands in for all of it: "This file cannot be read ...".
    public var sentence: String?

    public init(headline: String = "", items: [Item] = [], unlisted: Int = 0, code: SQLPreviewDocument? = nil, sentence: String? = nil) {
        self.headline = headline
        self.items = items
        self.unlisted = unlisted
        self.code = code
        self.sentence = sentence
    }

    /// The lines as they are drawn in a view of this size: for the tests, and what VoiceOver
    /// reads. An item is "name  value".
    public func lines(in size: NSSize) -> [String] {
        CompactOverviewView.layout(self, in: size, dark: false).map(\.plain)
    }
}

/// The view that draws a CompactContent.
public final class CompactOverviewView: NSView {
    public var content = CompactContent() {
        didSet {
            needsDisplay = true
            setAccessibilityValue(spoken)
        }
    }
    /// In a picture the view brings its own background; in Quick Look the panel is behind it.
    var paints = false { didSet { needsDisplay = true } }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Overview")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { false }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
        setAccessibilityValue(spoken)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Everything, not only what fits: VoiceOver is not short of room.
    private var spoken: String {
        if let sentence = content.sentence { return sentence }
        var parts: [String] = []
        if !content.headline.isEmpty { parts.append(content.headline) }
        if let code = content.code {
            parts.append(String(code.text.prefix(2_000)))
        } else {
            parts.append(contentsOf: content.items.prefix(50).map { $0.value.isEmpty ? $0.name : "\($0.name), \($0.value)" })
            let rest = content.items.count - min(50, content.items.count) + content.unlisted
            if rest > 0 { parts.append("and \(Self.number(rest)) more") }
        }
        return parts.joined(separator: "\n")
    }

    // MARK: the lines

    static let margin: CGFloat = 10
    static let top: CGFloat = 8
    static var textFont: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize) }
    static var headFont: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold) }
    static var valueFont: NSFont { .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular) }
    static var codeFont: NSFont { .monospacedSystemFont(ofSize: 10, weight: .regular) }

    static func height(of font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) + 3 }

    /// One drawn line: what is at the left, what is at the right, and where.
    struct Line {
        var left: NSAttributedString
        var right: NSAttributedString?
        var frame: NSRect
        /// More than one line high: a headline or a sentence that wraps.
        var wraps = false
        var centred = false
        var plain: String { right.map { "\(left.string)  \($0.string)" } ?? left.string }
    }

    private static func number(_ value: Int) -> String {
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        return numbers.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func text(_ string: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
    }

    /// How high `text` is when it wraps at whole words within `width`, at most `lines` lines.
    private static func wrapped(_ text: NSAttributedString, width: CGFloat, lines: Int, font: NSFont) -> CGFloat {
        let one = height(of: font)
        let needed = text.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height
        let single = max(1, text.boundingRect(with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
        return min(CGFloat(lines), max(1, (needed / single).rounded())) * one
    }

    /// Where every line goes in a view of this size. Only lines that fit whole are in it.
    static func layout(_ content: CompactContent, in size: NSSize, dark: Bool) -> [Line] {
        let width = size.width - 2 * margin
        guard width >= 40, size.height >= 30 else { return [] }
        var lines: [Line] = []
        if let sentence = content.sentence {
            let words = text(sentence, textFont, .secondaryLabelColor)
            let one = height(of: textFont)
            let most = max(1, Int((size.height - 2 * top) / one))
            let high = wrapped(words, width: width, lines: most, font: textFont)
            lines.append(Line(left: words, frame: NSRect(x: margin, y: max(top, (size.height - high) / 2), width: width, height: high), wraps: true, centred: true))
            return lines
        }
        var y = top
        if !content.headline.isEmpty {
            let words = text(content.headline, headFont, .labelColor)
            let high = wrapped(words, width: width, lines: 2, font: headFont)
            guard y + high <= size.height else { return lines }
            lines.append(Line(left: words, frame: NSRect(x: margin, y: y, width: width, height: high), wraps: true))
            y += high + 3
        }
        if let code = content.code {
            let one = height(of: codeFont) - 1
            let room = Int((size.height - y - 4) / one)
            guard room > 0 else { return lines }
            let theme = PreviewTheme(dark: dark)
            let whole = SQLPreviewViewController.attributed(code, theme: theme, font: codeFont)
            let string = whole.string as NSString
            var start = 0
            while start < string.length, lines.count < 400 {
                let range = string.lineRange(for: NSRange(location: start, length: 0))
                var shown = range
                while shown.length > 0, let last = Unicode.Scalar(string.character(at: shown.location + shown.length - 1)), CharacterSet.newlines.contains(last) { shown.length -= 1 }
                // (A line of a thousand characters is drawn as its beginning: the rest is never seen.)
                shown.length = min(shown.length, 400)
                let drawn = y + one <= size.height - 4
                guard drawn else { break }
                lines.append(Line(left: whole.attributedSubstring(from: shown), frame: NSRect(x: margin, y: y, width: width, height: one)))
                y += one
                start = range.location + max(1, range.length)
            }
            return lines
        }
        let one = height(of: textFont)
        let room = Int((size.height - y - 4) / one)
        guard room > 0 else { return lines }
        let all = content.items.count + content.unlisted
        var listed = min(content.items.count, room)
        // (The last line says how many there are besides, where not everything has a line.)
        if listed < all { listed = min(listed, room - 1) }
        for item in content.items.prefix(listed) {
            lines.append(Line(left: text(item.name, textFont, .labelColor), right: item.value.isEmpty ? nil : text(item.value, valueFont, .secondaryLabelColor),
                              frame: NSRect(x: margin, y: y, width: width, height: one)))
            y += one
        }
        if listed < all {
            let words = listed == 0 ? "\(number(all)) in all" : "and \(number(all - listed)) more"
            lines.append(Line(left: text(words, textFont, .tertiaryLabelColor), frame: NSRect(x: margin, y: y, width: width, height: one)))
        }
        return lines
    }

    public override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if paints {
            (content.code != nil && content.sentence == nil ? PreviewTheme(dark: dark).background : NSColor.windowBackgroundColor).setFill()
            bounds.fill()
        } else if content.code != nil, content.sentence == nil {
            // (SQL has the editor's ground, as in the full preview.)
            PreviewTheme(dark: dark).background.setFill()
            bounds.fill()
        }
        for line in Self.layout(content, in: bounds.size, dark: dark) {
            if line.wraps {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byWordWrapping
                style.alignment = line.centred ? .center : .natural
                let words = NSMutableAttributedString(attributedString: line.left)
                words.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: words.length))
                words.draw(with: line.frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                continue
            }
            var left = line.frame
            if let right = line.right {
                // The value keeps its width up to half of the line; the name has the rest.
                let wanted = ceil(right.size().width)
                let given = min(wanted, floor(line.frame.width / 2))
                Self.draw(right, in: NSRect(x: line.frame.maxX - given, y: line.frame.minY, width: given, height: line.frame.height), mode: .byTruncatingTail, alignment: .right)
                left.size.width -= given + 8
            }
            Self.draw(line.left, in: left, mode: line.right == nil ? .byTruncatingTail : .byTruncatingMiddle, alignment: .left)
        }
    }

    private static func draw(_ words: NSAttributedString, in rect: NSRect, mode: NSLineBreakMode, alignment: NSTextAlignment) {
        guard rect.width > 8 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        style.alignment = alignment
        // (A line that is cut is not also set tighter: lines of code keep their columns.)
        style.allowsDefaultTighteningForTruncation = false
        let styled = NSMutableAttributedString(attributedString: words)
        styled.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: styled.length))
        styled.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// The two faces of a preview, the full layout and the short overview, and which one shows.
///
/// The full layout is a view of its own inside the preview's root, and it follows the root's
/// size as a wish, not as a demand: whatever the layout would like as its least size (a line
/// of text that does not want to be cut, a list's width), the root has the size it is given
/// from outside, a pane of 200 points included, and the layout is clipped where it does not
/// fit. A preview never says how large it has to be.
final class PreviewFaces {
    let full = NSView()
    let compact = CompactOverviewView()
    private(set) var isCompact = false

    func install(in root: NSView) {
        root.clipsToBounds = true
        full.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(full)
        compact.frame = root.bounds
        compact.autoresizingMask = [.width, .height]
        compact.isHidden = true
        root.addSubview(compact)
        let width = full.widthAnchor.constraint(equalTo: root.widthAnchor), height = full.heightAnchor.constraint(equalTo: root.heightAnchor)
        // (Below the priority at which a window is sized, 500: the size from outside wins.)
        width.priority = NSLayoutConstraint.Priority(499)
        height.priority = NSLayoutConstraint.Priority(499)
        NSLayoutConstraint.activate([full.leadingAnchor.constraint(equalTo: root.leadingAnchor), full.topAnchor.constraint(equalTo: root.topAnchor), width, height])
    }

    /// Shows the face that the size asks for. `adapts` false: always the full layout (a
    /// preview that is a part of another).
    func update(size: NSSize, adapts: Bool) {
        isCompact = adapts && PreviewSizing.isCompact(size)
        if compact.isHidden == isCompact { compact.isHidden = !isCompact }
        if full.isHidden != isCompact { full.isHidden = isCompact }
    }
}
