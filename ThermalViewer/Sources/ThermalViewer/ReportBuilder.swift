import CoreGraphics
import CoreText
import Foundation

/// One-page A4 PDF inspection report for a snapshot, drawn with CoreGraphics/CoreText (macOS and iOS).
enum ReportBuilder {
    struct Spot { var label: String; var point: PixelPoint }

    static func build(frame f: ProcessedFrame, item: MediaItem?, cameraModel: String, serial: String,
                      settings: ProcessingSettings, measurement m: MeasurementSettings,
                      spots: [Spot] = [], notes: String = "", to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        ctx.beginPDFPage(nil)
        // Flip to a top-left origin for layout; text is drawn un-flipped locally.
        ctx.translateBy(x: 0, y: box.height); ctx.scaleBy(x: 1, y: -1)
        let margin: CGFloat = 40
        var y: CGFloat = margin

        y = text(ctx, "Thermal inspection report", at: CGPoint(x: margin, y: y), size: 22, bold: true)
        let date = (item?.metadata["captured_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        y = text(ctx, "\(date.formatted(date: .long, time: .shortened)) · \(cameraModel) · S/N \(serial)",
                 at: CGPoint(x: margin, y: y + 4), size: 10, gray: true)
        y += 14

        // Image with markers.
        let side: CGFloat = 360
        let imgRect = CGRect(x: margin, y: y, width: side, height: side * CGFloat(f.height) / CGFloat(f.width))
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.translateBy(x: imgRect.minX, y: imgRect.maxY); ctx.scaleBy(x: 1, y: -1)
        ctx.draw(f.image, in: CGRect(origin: .zero, size: imgRect.size))
        ctx.restoreGState()
        let sx = imgRect.width / CGFloat(f.width), sy = imgRect.height / CGFloat(f.height)
        func pt(_ p: PixelPoint) -> CGPoint { CGPoint(x: imgRect.minX + (CGFloat(p.x) + 0.5) * sx, y: imgRect.minY + (CGFloat(p.y) + 0.5) * sy) }
        marker(ctx, pt(f.maxPoint), label: "Max", color: CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 1))
        marker(ctx, pt(f.minPoint), label: "Min", color: CGColor(red: 0.2, green: 0.8, blue: 1, alpha: 1))
        marker(ctx, pt(PixelPoint(x: f.width / 2, y: f.height / 2)), label: "C", color: CGColor(gray: 1, alpha: 1))
        for (i, s) in spots.enumerated() {
            marker(ctx, pt(s.point), label: "S\(i + 1)", color: CGColor(red: 0.3, green: 1, blue: 0.3, alpha: 1))
        }

        // Colour scale.
        let scaleRect = CGRect(x: imgRect.maxX + 12, y: imgRect.minY, width: 14, height: imgRect.height)
        let lut = settings.palette.lut
        for i in 0..<256 {
            let v = lut[255 - i]
            ctx.setFillColor(CGColor(red: CGFloat(v & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                                     blue: CGFloat((v >> 16) & 0xff) / 255, alpha: 1))
            ctx.fill(CGRect(x: scaleRect.minX, y: scaleRect.minY + scaleRect.height * CGFloat(i) / 256,
                            width: scaleRect.width, height: scaleRect.height / 256 + 0.5))
        }
        _ = text(ctx, m.format(f.displayHigh, f), at: CGPoint(x: scaleRect.maxX + 4, y: scaleRect.minY), size: 9)
        _ = text(ctx, m.format(f.displayLow, f), at: CGPoint(x: scaleRect.maxX + 4, y: scaleRect.maxY - 11), size: 9)
        y = imgRect.maxY + 20

        // Readings table.
        y = text(ctx, "Measurements", at: CGPoint(x: margin, y: y), size: 13, bold: true) + 4
        var rows: [(String, String)] = [
            ("Maximum", m.format(f.maxValue, f)), ("Minimum", m.format(f.minValue, f)),
            ("Centre", m.format(f.centerValue, f)),
        ]
        for (i, s) in spots.enumerated() {
            if let v = f.value(at: s.point) { rows.append(("Spot S\(i + 1)\(s.label.isEmpty ? "" : " – \(s.label)")", m.format(v, f))) }
        }
        rows.append(("Difference max − min", f.celsius == nil
                     ? "\(Int((f.maxValue - f.minValue).rounded())) counts"
                     : String(format: "%.1f %@", m.value(f.maxValue, f) - m.value(f.minValue, f), m.fahrenheit ? "°F" : "°C")))
        y = table(ctx, rows, at: CGPoint(x: margin, y: y))
        y += 14

        y = text(ctx, "Parameters", at: CGPoint(x: margin, y: y), size: 13, bold: true) + 4
        y = table(ctx, [
            ("Emissivity", String(format: "%.2f", m.emissivity)),
            ("Reflected temperature", String(format: "%.1f °C", m.reflectedTemp)),
            ("Distance", String(format: "%.1f m", m.distance)),
            ("Humidity", String(format: "%.0f %%", m.humidity)),
            ("Range", f.highRange ? "High temperature" : "Normal"),
            ("Palette", settings.palette.rawValue),
            ("Correction", f.mode.rawValue),
            ("Sensor temperature", String(format: "%.1f °C", f.fpaTemp)),
        ], at: CGPoint(x: margin, y: y))
        if f.celsius == nil {
            y = text(ctx, "Values are relative sensor counts: radiometric calibration was not available.",
                     at: CGPoint(x: margin, y: y + 6), size: 9, gray: true)
        }
        if !notes.isEmpty {
            y = text(ctx, "Notes", at: CGPoint(x: margin, y: y + 14), size: 13, bold: true) + 4
            y = text(ctx, notes, at: CGPoint(x: margin, y: y), size: 10, width: box.width - 2 * margin)
        }
        _ = text(ctx, "Generated by ThermalViewer", at: CGPoint(x: margin, y: box.height - margin), size: 8, gray: true)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    @discardableResult
    private static func text(_ ctx: CGContext, _ s: String, at p: CGPoint, size: CGFloat, bold: Bool = false,
                             gray: Bool = false, width: CGFloat = 515) -> CGFloat {
        let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
        let color = gray ? CGColor(gray: 0.4, alpha: 1) : CGColor(gray: 0, alpha: 1)
        let attr = NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        let setter = CTFramesetterCreateWithAttributedString(attr)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                                                               CGSize(width: width, height: .greatestFiniteMagnitude), nil)
        ctx.saveGState()
        // Local un-flip so glyphs are upright.
        ctx.translateBy(x: p.x, y: p.y + fit.height); ctx.scaleBy(x: 1, y: -1)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(origin: .zero, size: CGSize(width: width, height: fit.height)), transform: nil), nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
        return p.y + fit.height
    }

    private static func table(_ ctx: CGContext, _ rows: [(String, String)], at p: CGPoint) -> CGFloat {
        var y = p.y
        for (i, r) in rows.enumerated() {
            if i % 2 == 0 {
                ctx.setFillColor(CGColor(gray: 0.94, alpha: 1))
                ctx.fill(CGRect(x: p.x - 4, y: y - 1, width: 300, height: 16))
            }
            text(ctx, r.0, at: CGPoint(x: p.x, y: y), size: 10)
            text(ctx, r.1, at: CGPoint(x: p.x + 180, y: y), size: 10, bold: true)
            y += 16
        }
        return y
    }

    private static func marker(_ ctx: CGContext, _ c: CGPoint, label: String, color: CGColor) {
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.8)); ctx.setLineWidth(3)
        ctx.strokeEllipse(in: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10))
        ctx.setStrokeColor(color); ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 8, nil)
        let attr = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.saveGState()
        ctx.translateBy(x: c.x + 7, y: c.y + 3); ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
