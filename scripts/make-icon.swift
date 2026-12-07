// Draws the app icon set from Resources/AppIcon.svg.
//
//   swift scripts/make-icon.swift <AppIcon.svg> <AppIcon.iconset dir> [preview.png]
//
// The drawing is the whole icon on a 1024 unit grid: a charcoal rounded-rectangle tile (824 of
// 1024 units, as Apple's icon grid) with its shadow, and on it the DuckDB mark, whose shapes are
// those of the official icon (ThirdParty/logo). It is rasterised as vector at every size. The two
// smallest sizes are drawn a little larger, which pushes the shadow out of the frame, so that
// the mark stays readable.
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2, let icon = NSImage(contentsOf: URL(fileURLWithPath: args[0])), icon.isValid else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <AppIcon.svg> <iconset dir> [preview.png]\n".utf8))
    exit(1)
}
let iconset = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

/// The icon at `pixels` x `pixels`.
func render(pixels: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = CGSize(width: pixels, height: pixels)
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.interpolationQuality = .high
    // The tile is 824 of 1024 units; when small it fills 896 of them.
    let side = CGFloat(pixels) * (pixels <= 32 ? 896.0 / 824.0 : 1)
    let origin = (CGFloat(pixels) - side) / 2
    icon.draw(in: CGRect(x: origin, y: origin, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func write(_ rep: NSBitmapImageRep, to url: URL) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    try write(render(pixels: points * scale), to: iconset.appendingPathComponent(name))
}
if args.count >= 3 { try write(render(pixels: 512), to: URL(fileURLWithPath: args[2])) }
print("wrote \(iconset.path)")
