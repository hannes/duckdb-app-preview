// Fonts, colours and small views that the database window's parts share. The chrome is the
// system's; only code and data use DuckDB's colours and the monospaced font of the settings.
import AppKit
import LauncherCore

@MainActor
enum WorkbenchTheme {
    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }

    /// The font of the settings (the terminal's), at its size or another: the chosen family if
    /// it is there, else the system's monospaced font.
    static func monospacedFont(_ settings: AppSettings, size: CGFloat? = nil) -> NSFont {
        let size = size ?? CGFloat(settings.fontSize)
        if let name = settings.fontName,
           let font = NSFont(name: name, size: size) ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func symbol(_ name: String, _ description: String, size: CGFloat? = nil, weight: NSFont.Weight = .regular) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage(size: NSSize(width: 16, height: 16))
        guard let size else { return image }
        return image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)) ?? image
    }

    /// A symbol in one colour, for drawing by hand (a template image drawn into a view is black whatever colour is set).
    static func tinted(_ symbol: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// A hairline in the separator colour, horizontal or vertical.
    static func separator(vertical: Bool = false) -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        if vertical { box.widthAnchor.constraint(equalToConstant: 1).isActive = true } else { box.heightAnchor.constraint(equalToConstant: 1).isActive = true }
        return box
    }


    /// A progress indicator that says what it is the progress of to somebody who cannot see it turn.
    static func progress(_ name: String) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.setAccessibilityLabel(name)
        return indicator
    }

    static func label(_ text: String = "", size: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }
}

/// A view that fills itself with one colour, which follows the appearance.
final class FilledView: NSView {
    var fill: NSColor? { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = fill?.cgColor
    }
    init(_ fill: NSColor? = nil) {
        self.fill = fill
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

extension NSView {
    /// Pins the view to all four edges of `other` (its superview, usually).
    func pin(to other: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: other.topAnchor, constant: insets.top),
            leadingAnchor.constraint(equalTo: other.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: other.trailingAnchor, constant: -insets.right),
            bottomAnchor.constraint(equalTo: other.bottomAnchor, constant: -insets.bottom),
        ])
    }
}
