// What is under a point of a chart: the scene's data items flattened into targets in the
// picture's coordinates. Hover reads the nearest one; a later stage can take a click on one
// (its path leads back to the item and its datum) or all targets inside a dragged rectangle.
// Our own code; Foundation only.
import Foundation

/// The fields behind a chart's two positions, for whoever describes the chart without drawing
/// it (accessibility, the text form). Optional: a scene without it is still a whole scene.
public struct SceneEncoding: Equatable, Sendable {
    public struct Channel: Equatable, Sendable {
        /// The datum's member that holds the value.
        public var field: String
        public var title: String
        public var isNumeric: Bool
        public init(field: String, title: String, isNumeric: Bool) {
            self.field = field
            self.title = title
            self.isNumeric = isNumeric
        }
    }
    public var x: Channel?
    public var y: Channel?
    public init(x: Channel? = nil, y: Channel? = nil) {
        self.x = x
        self.y = y
    }
}

/// One data item of a scene, where it is in the picture.
public struct HitTarget: Equatable, Sendable {
    /// From the root's item to this one: mark index, item index, mark index, item index, …
    /// (`Scene.item(at:)` follows it).
    public var path: [Int]
    public var markName: String?
    public var markType: MarkType
    /// The item's box in the picture's coordinates.
    public var bounds: Bounds
    public var centerX: Double
    public var centerY: Double
    public var datum: DataRow?
    public var description: String?
    /// The description's parts, where the item has them apart.
    public var descriptionLines: [String]?

    /// The path of the mark the item belongs to (the item's path without its last index):
    /// the same for all points of one line.
    public var markPath: [Int] { Array(path.dropLast()) }

    /// What a readout shows: the description's parts ("day: Mon", "orders: 31"), or without
    /// one the datum's fields by name.
    public var lines: [String] {
        if let descriptionLines, !descriptionLines.isEmpty { return descriptionLines }
        if let description, !description.isEmpty { return description.components(separatedBy: "; ") }
        guard let datum else { return [] }
        return datum.keys.sorted().map { "\($0): \(datum[$0]!.text)" }
    }
}

public struct SceneHitTester: Sendable {
    public private(set) var targets: [HitTarget] = []

    public init(scene: Scene, geometry: SceneGeometry = SceneGeometry()) {
        guard let rootItem = scene.root.items.first else { return }
        collect(rootItem.marks, offsetX: scene.originX + rootItem.x, offsetY: scene.originY + rootItem.y, path: [], geometry: geometry)
    }

    private mutating func collect(_ marks: [SceneMark], offsetX: Double, offsetY: Double, path: [Int], geometry: SceneGeometry) {
        for (m, mark) in marks.enumerated() {
            if mark.type == .group {
                // Axes, legends and titles hold no data items.
                guard mark.role == "mark" || mark.role == "scope" || mark.role == "frame" else { continue }
                for (i, item) in mark.items.enumerated() {
                    collect(item.marks, offsetX: offsetX + item.x, offsetY: offsetY + item.y, path: path + [m, i], geometry: geometry)
                }
                continue
            }
            guard mark.role == "mark" else { continue }
            for (i, item) in mark.items.enumerated() {
                if mark.type == .line || mark.type == .area {
                    guard item.defined ?? true else { continue }
                    let x = offsetX + item.x, y = offsetY + item.y
                    targets.append(HitTarget(path: path + [m, i], markName: mark.name, markType: mark.type,
                                             bounds: Bounds(x - 3, y - 3, x + 3, y + 3), centerX: x, centerY: y,
                                             datum: item.datum, description: item.description, descriptionLines: item.descriptionLines))
                } else {
                    if mark.type == .text, item.opacity == 0 { continue }
                    let b = geometry.bounds(of: item, type: mark.type).translated(offsetX, offsetY)
                    guard !b.isEmpty else { continue }
                    targets.append(HitTarget(path: path + [m, i], markName: mark.name, markType: mark.type, bounds: b,
                                             centerX: (b.x1 + b.x2) / 2, centerY: (b.y1 + b.y2) / 2,
                                             datum: item.datum, description: item.description, descriptionLines: item.descriptionLines))
                }
            }
        }
    }

    /// The target a pointer at (x, y) means: a rect it is inside of (the smallest, when
    /// several lie over each other); otherwise the nearest symbol, text or rule by its
    /// middle, or for a line or area the point of it nearest in x, whichever is closer;
    /// nothing when all are further than `maxDistance`.
    public func nearest(toX x: Double, y: Double, maxDistance: Double = 24) -> HitTarget? {
        var inside: HitTarget?
        var insideArea = Double.infinity
        for t in targets where t.markType == .rect && t.bounds.contains(x, y) {
            let area = t.bounds.width * t.bounds.height
            if area < insideArea { inside = t; insideArea = area }
        }
        if let inside { return inside }

        var best: HitTarget?
        var bestDistance = maxDistance
        // The nearest point in x of every line and area.
        var perPath: [[Int]: (HitTarget, Double)] = [:]
        for t in targets {
            let dx = t.centerX - x, dy = t.centerY - y
            switch t.markType {
            case .line, .area:
                let key = t.markPath
                if let have = perPath[key], have.1 <= abs(dx) { continue }
                perPath[key] = (t, abs(dx))
            case .rect:
                // Outside the bar: the distance to its box.
                let ex = max(t.bounds.x1 - x, 0, x - t.bounds.x2), ey = max(t.bounds.y1 - y, 0, y - t.bounds.y2)
                let d = (ex * ex + ey * ey).squareRoot()
                if d <= bestDistance { best = t; bestDistance = d }
            default:
                let d = (dx * dx + dy * dy).squareRoot()
                if d <= bestDistance { best = t; bestDistance = d }
            }
        }
        for (t, _) in perPath.values.sorted(by: { $0.0.path.lexicographicallyPrecedes($1.0.path) }) {
            let dx = t.centerX - x, dy = t.centerY - y
            let d = (dx * dx + dy * dy).squareRoot()
            if d < bestDistance || (d == bestDistance && best == nil) { best = t; bestDistance = d }
        }
        return best
    }

    /// The targets whose boxes touch the rectangle: what a brush would select.
    public func targets(in rect: Bounds) -> [HitTarget] {
        targets.filter { $0.bounds.x1 <= rect.x2 && $0.bounds.x2 >= rect.x1 && $0.bounds.y1 <= rect.y2 && $0.bounds.y2 >= rect.y1 }
    }
}

extension Scene {
    /// The item a target's path leads to, and the mark it is in.
    public func item(at path: [Int]) -> (mark: SceneMark, item: SceneItem)? {
        guard var item = root.items.first, path.count >= 2, path.count % 2 == 0 else { return nil }
        var mark = root
        var k = 0
        while k < path.count {
            guard path[k] >= 0, path[k] < item.marks.count else { return nil }
            mark = item.marks[path[k]]
            guard path[k + 1] >= 0, path[k + 1] < mark.items.count else { return nil }
            item = mark.items[path[k + 1]]
            k += 2
        }
        return (mark, item)
    }
}
