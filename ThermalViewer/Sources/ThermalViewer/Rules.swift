import SwiftUI

/// A measurement rule drawn on the image, in normalised image coordinates (0...1).
struct MeasureRule: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case point, line, box }
    var id = UUID()
    var kind: Kind
    var a: CGPoint
    var b: CGPoint

    struct Stats { var min: Float; var max: Float; var avg: Float; var minPt: PixelPoint; var maxPt: PixelPoint }

    /// Min / max / average of the frame's (unsmoothed) values on the rule.
    func stats(_ f: ProcessedFrame) -> Stats? {
        func px(_ p: CGPoint) -> PixelPoint {
            PixelPoint(x: min(max(Int(p.x * CGFloat(f.width)), 0), f.width - 1),
                       y: min(max(Int(p.y * CGFloat(f.height)), 0), f.height - 1))
        }
        var pts: [PixelPoint] = []
        let p0 = px(a), p1 = px(b)
        switch kind {
        case .point: pts = [p0]
        case .line:
            let n = max(abs(p1.x - p0.x), abs(p1.y - p0.y), 1)
            for i in 0...n {
                let t = Float(i) / Float(n)
                pts.append(PixelPoint(x: Int((Float(p0.x) + Float(p1.x - p0.x) * t).rounded()),
                                      y: Int((Float(p0.y) + Float(p1.y - p0.y) * t).rounded())))
            }
        case .box:
            for y in min(p0.y, p1.y)...max(p0.y, p1.y) { for x in min(p0.x, p1.x)...max(p0.x, p1.x) { pts.append(PixelPoint(x: x, y: y)) } }
        }
        var s = Stats(min: .greatestFiniteMagnitude, max: -.greatestFiniteMagnitude, avg: 0, minPt: p0, maxPt: p0)
        var sum: Float = 0
        for p in pts {
            guard let v = f.value(at: p) else { continue }
            if v < s.min { s.min = v; s.minPt = p }
            if v > s.max { s.max = v; s.maxPt = p }
            sum += v
        }
        guard !pts.isEmpty else { return nil }
        s.avg = sum / Float(pts.count)
        return s
    }

    func label(_ index: Int) -> String {
        switch kind { case .point: return "P\(index)"; case .line: return "L\(index)"; case .box: return "B\(index)" }
    }

    func summary(_ f: ProcessedFrame, _ m: MeasurementSettings, index: Int) -> String {
        guard let s = stats(f) else { return label(index) }
        if kind == .point { return "\(label(index)) \(m.format(s.max, f))" }
        return "\(label(index)) max \(m.format(s.max, f)) min \(m.format(s.min, f)) avg \(m.format(s.avg, f))"
    }
}

enum RuleTool: String, CaseIterable, Identifiable {
    case spot = "Spot", point = "Point", line = "Line", box = "Box"
    var id: String { rawValue }
    var icon: String {
        switch self { case .spot: return "scope"; case .point: return "smallcircle.filled.circle"
        case .line: return "line.diagonal"; case .box: return "rectangle.dashed" }
    }
}

/// Thermal image with markers, rules and gestures (shared by macOS and iOS).
/// Tap with `.spot` moves the spot meter; with point/line/box, tap or drag adds a rule.
struct ThermalCanvas: View {
    let frame: ProcessedFrame
    let measurement: MeasurementSettings
    @Binding var rules: [MeasureRule]
    @Binding var spot: PixelPoint?
    var tool: RuleTool = .spot
    var hover: Binding<PixelPoint?>? = nil
    @State private var draft: MeasureRule?

    var body: some View {
        GeometryReader { geo in
            let aspect = CGFloat(frame.width) / CGFloat(frame.height)
            let size = geo.size.width / geo.size.height > aspect
                ? CGSize(width: geo.size.height * aspect, height: geo.size.height)
                : CGSize(width: geo.size.width, height: geo.size.width / aspect)
            let origin = CGPoint(x: (geo.size.width - size.width) / 2, y: (geo.size.height - size.height) / 2)
            let toView = { (p: CGPoint) in CGPoint(x: origin.x + p.x * size.width, y: origin.y + p.y * size.height) }
            let pixView = { (p: PixelPoint) in toView(CGPoint(x: (CGFloat(p.x) + 0.5) / CGFloat(frame.width),
                                                               y: (CGFloat(p.y) + 0.5) / CGFloat(frame.height))) }
            let norm = { (p: CGPoint) in CGPoint(x: min(max((p.x - origin.x) / size.width, 0), 1),
                                                 y: min(max((p.y - origin.y) / size.height, 0), 1)) }
            ZStack(alignment: .topLeading) {
                Image(decorative: frame.image, scale: 1).resizable().interpolation(.high)
                    .frame(width: size.width, height: size.height).offset(x: origin.x, y: origin.y)
                if measurement.showMax { tag(frame.maxPoint, .red, measurement.format(frame.maxValue, frame), pixView) }
                if measurement.showMin { tag(frame.minPoint, .cyan, measurement.format(frame.minValue, frame), pixView) }
                if measurement.showCenter {
                    Image(systemName: "plus").foregroundStyle(.white).shadow(color: .black, radius: 1)
                        .position(pixView(PixelPoint(x: frame.width / 2, y: frame.height / 2)))
                }
                if let s = spot, let v = frame.value(at: s) {
                    Image(systemName: "scope").foregroundStyle(.green).shadow(color: .black, radius: 1).position(pixView(s))
                    label(measurement.format(v, frame)).position(x: pixView(s).x, y: pixView(s).y - 16)
                }
                ForEach(Array((rules + (draft.map { [$0] } ?? [])).enumerated()), id: \.element.id) { i, r in
                    ruleView(r, index: i + 1, toView: toView, pixView: pixView)
                }
                if !measurement.labelsAtRules && !rules.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(rules.enumerated()), id: \.element.id) { i, r in
                            Text(r.summary(frame, measurement, index: i + 1))
                        }
                    }
                    .font(.system(size: 11, design: .monospaced)).padding(6)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6)).foregroundStyle(.white)
                    .offset(x: origin.x + 6, y: origin.y + 6)
                }
            }
            // Fill the whole view: the image is placed with .offset, which does not affect layout, so
            // without this the hit area is only image-sized and pinned to the top-left corner.
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard tool != .spot else { return }
                    let a = norm(g.startLocation), b = norm(g.location)
                    let kind: MeasureRule.Kind = tool == .point ? .point : (tool == .line ? .line : .box)
                    draft = MeasureRule(id: draft?.id ?? UUID(), kind: kind, a: kind == .point ? b : a, b: b)
                }
                .onEnded { g in
                    if tool == .spot {
                        let p = norm(g.location)
                        spot = PixelPoint(x: min(Int(p.x * CGFloat(frame.width)), frame.width - 1),
                                          y: min(Int(p.y * CGFloat(frame.height)), frame.height - 1))
                    } else if var d = draft {
                        if d.kind != .point, hypot(d.a.x - d.b.x, d.a.y - d.b.y) < 0.03 { d.kind = .point; d.a = d.b }
                        rules.append(d)
                    }
                    draft = nil
                })
            #if os(macOS)
            .onContinuousHover { phase in
                guard let hover else { return }
                if case .active(let p) = phase, p.x >= origin.x, p.y >= origin.y,
                   p.x < origin.x + size.width, p.y < origin.y + size.height {
                    let n = norm(p)
                    hover.wrappedValue = PixelPoint(x: Int(n.x * CGFloat(frame.width)), y: Int(n.y * CGFloat(frame.height)))
                } else { hover.wrappedValue = nil }
            }
            #endif
        }
    }

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
    }

    private func tag(_ p: PixelPoint, _ c: Color, _ text: String, _ pixView: (PixelPoint) -> CGPoint) -> some View {
        let at = pixView(p)
        return ZStack {
            Image(systemName: "triangle.fill").font(.system(size: 10)).foregroundStyle(c)
                .rotationEffect(.degrees(c == .cyan ? 180 : 0)).shadow(color: .black, radius: 1).position(at)
            label(text).position(x: at.x, y: at.y + (c == .cyan ? 16 : -16))
        }
    }

    @ViewBuilder
    private func ruleView(_ r: MeasureRule, index: Int, toView: @escaping (CGPoint) -> CGPoint,
                          pixView: @escaping (PixelPoint) -> CGPoint) -> some View {
        let a = toView(r.a), b = toView(r.b)
        let color = Color.green
        Group {
            switch r.kind {
            case .point:
                Circle().stroke(color, lineWidth: 2).frame(width: 12, height: 12).position(a)
            case .line:
                Path { p in p.move(to: a); p.addLine(to: b) }.stroke(color, lineWidth: 2)
            case .box:
                Path { p in p.addRect(CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))) }
                    .stroke(color, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            }
            if r.kind != .point, let s = r.stats(frame) {
                Circle().fill(.red).frame(width: 5, height: 5).position(pixView(s.maxPt))
            }
            if measurement.labelsAtRules {
                label(r.summary(frame, measurement, index: index))
                    .position(x: (r.kind == .point ? a.x : min(a.x, b.x)) + 70, y: min(a.y, b.y) - 12)
            }
        }
        .shadow(color: .black.opacity(0.6), radius: 1)
    }
}
