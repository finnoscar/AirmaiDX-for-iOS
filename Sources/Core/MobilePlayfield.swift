import CoreGraphics
import Foundation

/// Bits 0–32 are chart sensors, and 33–40 are the eight bezel buttons.
/// The guest adapter resolves chart names against its actual TouchPanelArea enum.
public enum MobilePlayfield {
    private static let bezelStart: CGFloat = 1.04
    private static let bezelEnd: CGFloat = 1.17
    private static let assistSizeScale: CGFloat = 1.2
    private static let directions: [CGPoint] = (0..<8).map {
        let angle = CGFloat($0) * .pi / 4
        return CGPoint(x: cos(angle), y: sin(angle))
    }

    /// This is also the radius drawn over the Metal layer, in view points.
    public static func assistRadius(layout: HDDDisplayLayout) -> CGFloat {
        let side = min(layout.frame.width, layout.frame.height)
        return side > 0 ? min(42, max(18, side * 0.05)) * assistSizeScale : 0
    }

    public static func inputBit(at point: CGPoint, layout: HDDDisplayLayout,
                                assistRadius: CGFloat = 0, keeping previous: Int? = nil) -> Int? {
        let display = layout.frame.offsetBy(dx: layout.viewport.minX, dy: layout.viewport.minY)
        let side = min(display.width, display.height)
        guard side > 0, layout.viewport.contains(point), point.y >= display.maxY - side else { return nil }
        func normalized(_ point: CGPoint) -> CGPoint {
            let radius = side * MaimaiTouchMesh.fieldRadiusScale
            return CGPoint(x: (point.x - display.midX) / radius, y: (point.y - (display.maxY - side / 2)) / radius)
        }
        let center = normalized(point)
        if let direct = bit(at: center) { return direct }
        guard assistRadius > 0 else { return nil }

        let centerDistance = hypot(center.x, center.y)
        // A circle reaching the bezel from inside must not press a cabinet button.
        let outer = centerDistance >= bezelStart
        guard centerDistance <= bezelEnd + assistRadius / (side * MaimaiTouchMesh.fieldRadiusScale) else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 41) { votes in
            votes.initialize(repeating: 0)
            func sampleRing(radius: CGFloat, weight: UInt8) {
                for direction in directions {
                    let sample = CGPoint(x: point.x + direction.x * radius,
                                         y: point.y + direction.y * radius)
                    guard layout.viewport.contains(sample), sample.y >= display.maxY - side,
                          let hit = bit(at: normalized(sample)), (hit >= 33) == outer else { continue }
                    votes[hit] += weight
                }
            }
            func pickHit() -> Int? {
                var winner: Int?
                var best: UInt8 = 0
                for index in votes.indices where votes[index] > 0 {
                    if votes[index] > best || (votes[index] == best && index == previous) {
                        winner = index
                        best = votes[index]
                    }
                }
                return winner
            }

            // Prefer the original contact area. The wider ring rescues misses
            // without redirecting touches that already worked in a gap.
            let originalRadius = assistRadius / assistSizeScale
            sampleRing(radius: originalRadius * 0.5, weight: 3)
            sampleRing(radius: originalRadius, weight: 1)
            if let hit = pickHit() { return hit }
            sampleRing(radius: assistRadius, weight: 1)
            return pickHit()
        }
    }

    /// Every sensor overlapped by the contact disk. Coordinates stay in view
    /// points; the shared mesh remains circular in full and cropped layouts.
    public static func inputMask(at point: CGPoint, layout: HDDDisplayLayout,
                                 radius: CGFloat, outerExtension: CGFloat = 0.10) -> UInt64 {
        sweptInputMask(from: point, to: point, layout: layout, radius: radius, outerExtension: outerExtension)
    }

    /// Menu controls are discrete targets. A gameplay contact disk must not
    /// press adjacent difficulty/score controls or interpolate through them.
    public static func navigationInputBit(at point: CGPoint, layout: HDDDisplayLayout,
                                          keeping previous: Int? = nil) -> Int? {
        let display = layout.frame.offsetBy(dx: layout.viewport.minX, dy: layout.viewport.minY)
        let side = min(display.width, display.height)
        guard side > 0, canShowAssist(at: point, layout: layout) else { return nil }
        let radius = side * MaimaiTouchMesh.fieldRadiusScale
        let center = CGPoint(x: (point.x - display.midX) / radius,
                             y: (point.y - (display.maxY - side / 2)) / radius)
        let distance = hypot(center.x, center.y)
        // Cover the visible inner portion of the cabinet's menu buttons.
        // This broader bezel is never used during gameplay.
        if distance >= 0.96, distance <= 1.21 {
            let sector = Int(floor((atan2(center.y, center.x) + .pi / 2) / (.pi / 4)))
            return 33 + ((sector % 8) + 8) % 8
        }
        return inputBit(at: point, layout: layout,
                        assistRadius: min(8, max(3, side * 0.012)), keeping: previous)
    }

    /// Exact capsule/polygon intersection, rather than samples that can skip a
    /// thin sensor. Only the current finger position can press a bezel button.
    public static func sweptInputMask(from start: CGPoint, to end: CGPoint, layout: HDDDisplayLayout,
                                      radius: CGFloat, outerExtension: CGFloat = 0.10) -> UInt64 {
        let display = layout.frame.offsetBy(dx: layout.viewport.minX, dy: layout.viewport.minY)
        let side = min(display.width, display.height)
        guard side > 0, canShowAssist(at: end, layout: layout) else { return 0 }
        let fieldRadius = side * MaimaiTouchMesh.fieldRadiusScale
        func normalize(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - display.midX) / fieldRadius,
                    y: (point.y - (display.maxY - side / 2)) / fieldRadius)
        }
        let b = normalize(end)
        let a = normalize(canShowAssist(at: start, layout: layout) ? start : end)
        let r = radius.isFinite ? max(0, min(radius / fieldRadius, 0.4)) : 0
        let expansion = outerExtension.isFinite ? max(0, min(outerExtension, 0.3)) : 0
        var mask: UInt64 = 0
        for shape in sensorShapes {
            // Extend only the outer edge of A, retaining its inner boundary.
            let polygon = shape.vertices.map { vertex in
                CGPoint(x: vertex.point.x + vertex.outward.x * expansion,
                        y: vertex.point.y + vertex.outward.y * expansion)
            }
            if capsuleIntersects(polygon, from: a, to: b, radius: r) { mask |= 1 << shape.bit }
        }
        if let direct = bit(at: b), direct >= 33 { mask |= 1 << direct }
        return mask
    }

    private struct Vertex {
        let point: CGPoint
        let outward: CGPoint
    }
    private struct SensorShape {
        let bit: Int
        let vertices: [Vertex]
    }
    private static let sensorShapes: [SensorShape] = MaimaiTouchSensor.all.flatMap { sensor in
        MaimaiTouchMesh.polygons(for: sensor).map { polygon in
            SensorShape(bit: sensor.semanticIndex, vertices: polygon.map { point in
                let length = hypot(point.x, point.y)
                let outward = sensor.ring == .a && length > 1.05
                    ? CGPoint(x: point.x / length, y: point.y / length) : .zero
                return Vertex(point: point, outward: outward)
            })
        }
    }

    private static func capsuleIntersects(_ polygon: [CGPoint], from a: CGPoint, to b: CGPoint, radius: CGFloat) -> Bool {
        var insideA = false, insideB = false
        var previous = polygon[polygon.count - 1]
        let squaredRadius = radius * radius + 1e-12
        for current in polygon {
            if (current.y > a.y) != (previous.y > a.y),
               a.x < (previous.x - current.x) * (a.y - current.y) / (previous.y - current.y) + current.x { insideA.toggle() }
            if (current.y > b.y) != (previous.y > b.y),
               b.x < (previous.x - current.x) * (b.y - current.y) / (previous.y - current.y) + current.x { insideB.toggle() }
            if segmentsIntersect(a, b, previous, current)
                || distanceSquared(a, previous, current) <= squaredRadius
                || distanceSquared(b, previous, current) <= squaredRadius
                || distanceSquared(previous, a, b) <= squaredRadius
                || distanceSquared(current, a, b) <= squaredRadius { return true }
            previous = current
        }
        return insideA || insideB
    }

    private static func distanceSquared(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let denominator = dx * dx + dy * dy
        let t = denominator > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / denominator)) : 0
        let x = p.x - a.x - t * dx, y = p.y - a.y - t * dy
        return x * x + y * y
    }

    private static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        let x = cross(a, b, c), y = cross(a, b, d), z = cross(c, d, a), w = cross(c, d, b)
        // Collinear and degenerate segments are handled by distanceSquared.
        return ((x > 0 && y < 0) || (x < 0 && y > 0)) && ((z > 0 && w < 0) || (z < 0 && w > 0))
    }

    public static func canShowAssist(at point: CGPoint, layout: HDDDisplayLayout) -> Bool {
        let side = min(layout.frame.width, layout.frame.height)
        return side > 0 && layout.viewport.contains(point) && point.y >= layout.frame.maxY + layout.viewport.minY - side
    }

    private static func bit(at point: CGPoint) -> Int? {
        let distance = hypot(point.x, point.y)
        // The bezel takes priority over the A sensors underneath it.
        if distance < bezelStart { return MaimaiTouchMesh.sensor(at: point)?.semanticIndex }
        guard distance <= bezelEnd else { return nil }
        let sector = Int(floor((atan2(point.y, point.x) + .pi / 2) / (.pi / 4)))
        return 33 + ((sector % 8) + 8) % 8
    }
}
