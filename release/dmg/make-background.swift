// Draws the background picture of the DuckDB disk image, and a composed preview of the window.
//
//   swift make-background.swift background <layout.json> <out dir>
//       writes background.png (1x) and background@2x.png; make-dmg.sh joins them into the
//       multi-resolution background.tiff with tiffutil.
//   swift make-background.swift preview <layout.json> <AppIcon.icns> <out.png> [light|dark] [version]
//       the window as Finder will show it, composed here (not a screenshot): the same background,
//       the app icon and the system's Applications folder icon at the layout's positions and
//       size, labels in Finder's label size, in a plain window frame.
//
// Everything is drawn from numbers in layout.json and the colours below; there is no hand-made
// picture. A neutral mid grey with the arrow in DuckDB yellow (0xfff100, the yellow of the
// icon). Finder draws the two icon labels itself, black in light
// appearance and white in dark, and shows the picture unchanged in both. So the picture is a
// mid-tone on which both read.
//
// Needs AppKit only, no window server session (it draws into bitmaps).
import AppKit

struct Palette {
    var top: UInt32, bottom: UInt32, arrow: UInt32, arrowAlpha: CGFloat, caption: UInt32, glow: UInt32
}
let palette = Palette(top: 0x86868b, bottom: 0x6e6e73, arrow: 0xfff100, arrowAlpha: 1, caption: 0xffffff, glow: 0x9a9aa0)

let args = Array(CommandLine.arguments.dropFirst())
func usage() -> Never {
    FileHandle.standardError.write(Data("usage: make-background.swift background <layout.json> <out dir>\n       make-background.swift preview <layout.json> <AppIcon.icns> <out.png> [light|dark]\n".utf8))
    exit(2)
}
guard args.count >= 3 else { usage() }

struct Point: Decodable { var x: CGFloat; var y: CGFloat; var name: String }
struct Layout: Decodable {
    struct Window: Decodable { var width: CGFloat; var height: CGFloat }
    struct Arrow: Decodable { var fromX: CGFloat; var toX: CGFloat; var y: CGFloat }
    struct Caption: Decodable { var text: String; var y: CGFloat }
    var volumeName: String
    var window: Window
    var iconSize: CGFloat
    var textSize: CGFloat
    var app: Point
    var applications: Point
    var arrow: Arrow
    var caption: Caption
}
let layout = try JSONDecoder().decode(Layout.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))

let deviceRGB = CGColorSpaceCreateDeviceRGB()
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: deviceRGB, components: [CGFloat((hex >> 16) & 0xff) / 255, CGFloat((hex >> 8) & 0xff) / 255,
                                                CGFloat(hex & 0xff) / 255, alpha])!
}
func nsColor(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor { NSColor(cgColor: rgb(hex, alpha))! }

/// A bitmap of `size` points at `scale`, drawn with y DOWN (Finder's coordinates).
func bitmap(_ size: CGSize, scale: CGFloat, _ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
    let cg = context.cgContext   // already maps points to pixels, because rep.size is in points
    cg.translateBy(x: 0, y: size.height)
    cg.scaleBy(x: 1, y: -1)
    draw(cg)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
func write(_ rep: NSBitmapImageRep, to path: String) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
/// Text centred on x, its top at y (y down).
func drawText(_ string: String, centreX: CGFloat, top: CGFloat, font: NSFont, color: NSColor, shadow: NSShadow? = nil) {
    var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    if let shadow { attributes[.shadow] = shadow }
    let text = NSAttributedString(string: string, attributes: attributes)
    let size = text.size()
    text.draw(at: CGPoint(x: (centreX - size.width / 2).rounded(), y: top))
}

/// The background picture itself: what is in the disk image.
func drawBackground(_ cg: CGContext) {
    let v = palette
    let w = layout.window.width, h = layout.window.height
    let gradient = CGGradient(colorsSpace: deviceRGB, colors: [rgb(v.top), rgb(v.bottom)] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
    // A soft lighter pool behind the two icons, so the eye goes there.
    for centre in [layout.app, layout.applications] {
        let glow = CGGradient(colorsSpace: deviceRGB, colors: [rgb(v.glow, 0.30), rgb(v.glow, 0)] as CFArray, locations: [0, 1])!
        cg.drawRadialGradient(glow, startCenter: CGPoint(x: centre.x, y: centre.y), startRadius: 0,
                              endCenter: CGPoint(x: centre.x, y: centre.y), endRadius: 150, options: [])
    }
    // The arrow: a shaft and a head, round joins.
    let a = layout.arrow
    let head: CGFloat = 26
    cg.setStrokeColor(rgb(v.arrow, v.arrowAlpha))
    cg.setLineWidth(9)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.move(to: CGPoint(x: a.fromX, y: a.y))
    cg.addLine(to: CGPoint(x: a.toX, y: a.y))
    cg.move(to: CGPoint(x: a.toX - head, y: a.y - head))
    cg.addLine(to: CGPoint(x: a.toX, y: a.y))
    cg.addLine(to: CGPoint(x: a.toX - head, y: a.y + head))
    cg.strokePath()
    // The one line of text.
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    shadow.shadowOffset = CGSize(width: 0, height: -1)
    shadow.shadowBlurRadius = 2
    drawText(layout.caption.text, centreX: w / 2, top: layout.caption.y, font: .systemFont(ofSize: 17, weight: .semibold),
             color: nsColor(v.caption), shadow: shadow)
    _ = h
}

switch args[0] {
case "background":
    let out = URL(fileURLWithPath: args[2])
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let size = CGSize(width: layout.window.width, height: layout.window.height)
    try write(bitmap(size, scale: 1) { drawBackground($0) }, to: out.appendingPathComponent("background.png").path)
    try write(bitmap(size, scale: 2) { drawBackground($0) }, to: out.appendingPathComponent("background@2x.png").path)
    print("wrote \(out.path)/background.png and background@2x.png (\(Int(size.width)) x \(Int(size.height)) pt)")

case "preview":
    guard args.count >= 4 else { usage() }
    let dark = args.count > 4 && args[4] == "dark"
    let title = layout.volumeName.replacingOccurrences(of: "{version}", with: args.count > 5 ? args[5] : "X.Y.Z")
    guard let appIcon = NSImage(contentsOfFile: args[2]) else { usage() }
    let folderIcon = NSWorkspace.shared.icon(forFile: "/Applications")
    let titleBar: CGFloat = 28, margin: CGFloat = 40
    let content = CGSize(width: layout.window.width, height: layout.window.height)
    let window = CGRect(x: margin, y: margin, width: content.width, height: content.height + titleBar)
    let canvas = CGSize(width: window.width + 2 * margin, height: window.height + 2 * margin + 10)
    let rep = bitmap(canvas, scale: 2) { cg in
        cg.setFillColor(rgb(dark ? 0x1e1e1e : 0xd9dde3)); cg.fill(CGRect(origin: .zero, size: canvas))   // a desktop
        let frame = CGPath(roundedRect: window, cornerWidth: 10, cornerHeight: 10, transform: nil)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: rgb(0x000000, 0.35))
        cg.addPath(frame); cg.setFillColor(rgb(dark ? 0x38383a : 0xececec)); cg.fillPath()
        cg.restoreGState()
        cg.saveGState()
        cg.addPath(frame); cg.clip()
        // title bar: traffic lights and the volume name
        for (i, hex) in [0xff5f57, 0xfebc2e, 0x28c840].enumerated() {
            cg.setFillColor(rgb(UInt32(hex)))
            cg.fillEllipse(in: CGRect(x: window.minX + 12 + CGFloat(i) * 20, y: window.minY + 8, width: 12, height: 12))
        }
        drawText(title, centreX: window.midX, top: window.minY + 6, font: .systemFont(ofSize: 13, weight: .bold),
                 color: dark ? nsColor(0xdddddd) : nsColor(0x3c3c3c))
        // content: the background picture exactly as shipped
        cg.translateBy(x: window.minX, y: window.minY + titleBar)
        cg.clip(to: CGRect(origin: .zero, size: content))
        drawBackground(cg)
        // the two icons at the layout's centres and size, and Finder's labels under them
        let s = layout.iconSize
        for (image, point, label) in [(appIcon, layout.app, "DuckDB"), (folderIcon, layout.applications, "Applications")] {
            image.draw(in: CGRect(x: point.x - s / 2, y: point.y - s / 2, width: s, height: s), from: .zero,
                       operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            drawText(label, centreX: point.x, top: point.y + s / 2 + 6, font: .systemFont(ofSize: layout.textSize),
                     color: dark ? .white : .black)
        }
        cg.restoreGState()
    }
    try write(rep, to: args[3])
    print("wrote \(args[3]) (\(dark ? "dark" : "light") appearance)")

default:
    usage()
}
