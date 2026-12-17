import SwiftUI

/// The IMBA wordmark drawn from lines, the same way the phone and imba.cl do it:
/// each stroke rises out of a thin lead line and the dots pop in at the end.
/// `trigger` restarts the drawing; with Reduce Motion it is simply shown drawn.
struct ImbaWordmarkView: View {
    var width: CGFloat = 84
    var trigger: Int = 0
    var duration: Double = 1.9
    var leadDepth: CGFloat = 150
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    private static let unit: CGFloat = 1000
    private static let top: CGFloat = 30
    private static let bottom: CGFloat = 372
    private static let stroke: CGFloat = 20

    /// Height of the letters alone, for aligning the mark in a bar.
    static func letterHeight(width: CGFloat) -> CGFloat { width * (bottom - top) / unit }

    var body: some View {
        let ground = Self.bottom + leadDepth
        TimelineView(.animation(paused: reduceMotion)) { context in
            let elapsed = context.date.timeIntervalSince(start)
            let progress = reduceMotion ? 1 : min(1, max(0, elapsed / duration))
            Canvas { canvas, size in
                let scale = size.width / Self.unit
                canvas.translateBy(x: 0, y: -Self.top * scale)
                canvas.scaleBy(x: scale, y: scale)
                Self.draw(in: &canvas, progress: progress, ground: ground)
            }
        }
        .frame(width: width, height: width * (ground - Self.top) / Self.unit)
        .accessibilityElement().accessibilityLabel("IMBA").accessibilityAddTraits(.isImage)
        .onChange(of: trigger) { _, _ in start = Date() }
        .onAppear { start = Date() }
    }

    private struct Stroke { var points: [CGPoint]; var path: Path; var lead: Path; var leadFraction: CGFloat; var delay: CGFloat }

    private static func strokes(ground: CGFloat) -> [Stroke] {
        let raw = ImbaWordmarkGeometry.strokes
        return raw.enumerated().map { index, source in
            // Every stroke starts at its lower end, so it grows upward out of its lead line.
            let ordered = (source[0].y < source[source.count - 1].y ? source.reversed() : source)
                .map { CGPoint(x: $0.x * unit, y: $0.y * unit) }
            let first = ordered[0]
            let leadLength = ground - first.y
            var length: CGFloat = 0
            for i in 1..<ordered.count { length += hypot(ordered[i].x - ordered[i - 1].x, ordered[i].y - ordered[i - 1].y) }
            var lead = Path(); lead.move(to: CGPoint(x: first.x, y: ground)); lead.addLine(to: first)
            return Stroke(points: ordered, path: softened(ordered), lead: lead,
                          leadFraction: leadLength / (leadLength + length),
                          delay: CGFloat(index) / CGFloat(raw.count) * 0.58)
        }
    }

    /// Polyline with softened corners (a quadratic through each vertex), as on the site.
    private static func softened(_ points: [CGPoint]) -> Path {
        var path = Path()
        path.move(to: points[0])
        guard points.count >= 3 else { points.dropFirst().forEach { path.addLine(to: $0) }; return path }
        for i in 1..<(points.count - 1) {
            let a = points[i - 1], o = points[i], b = points[i + 1]
            let la = hypot(o.x - a.x, o.y - a.y), lb = hypot(b.x - o.x, b.y - o.y)
            let radius = min(13, la * 0.45, lb * 0.45)
            if radius < 0.5 { path.addLine(to: o); continue }
            let p = CGPoint(x: o.x + (a.x - o.x) * radius / la, y: o.y + (a.y - o.y) * radius / la)
            let q = CGPoint(x: o.x + (b.x - o.x) * radius / lb, y: o.y + (b.y - o.y) * radius / lb)
            path.addLine(to: p)
            path.addQuadCurve(to: q, control: o)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    static func smooth(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    private static func draw(in canvas: inout GraphicsContext, progress: Double, ground: CGFloat) {
        let e = CGFloat(progress)
        let style = StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round)
        let leadStyle = StrokeStyle(lineWidth: 3.2, lineCap: .round)
        for item in strokes(ground: ground) {
            let n = smooth(item.delay, item.delay + 0.42, e)
            let lead = item.leadFraction > 0 ? min(1, n / item.leadFraction) : 1
            let letter = item.leadFraction < 1 ? max(0, (n - item.leadFraction) / (1 - item.leadFraction)) : n
            if lead > 0.001 {
                let opacity = 1 - smooth(0.9, 1, n)
                if opacity > 0.001 {
                    canvas.stroke(item.lead.trimmedPath(from: 0, to: lead), with: .color(Atlas.lead.opacity(opacity)), style: leadStyle)
                }
            }
            if letter > 0.001 {
                canvas.stroke(item.path.trimmedPath(from: 0, to: letter), with: .color(Atlas.text), style: style)
            }
        }
        for dot in ImbaWordmarkGeometry.dots {
            let scale = smooth(0.6 + dot.x * 0.32, 0.6 + dot.x * 0.32 + 0.08, e)
            guard scale > 0.001 else { continue }
            let radius = stroke / 2 * scale
            let rect = CGRect(x: dot.x * unit - radius, y: dot.y * unit - radius, width: radius * 2, height: radius * 2)
            canvas.fill(Path(ellipseIn: rect), with: .color(Atlas.accent))
        }
    }
}
