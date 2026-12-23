import Cocoa

class WaveformView: NSView {
    var samplesMg: [Float] = []
    var titleText: String = "Raw Linear Accel Magnitude (gravity removed, ~5 s)"
    var traceColor: NSColor = NSColor(calibratedRed: 0.22, green: 0.85, blue: 0.96, alpha: 1.0)
    var externalMaxMg: Float? = nil
    private(set) var smoothMaxMg: Float = 10.0
    private var cachedScaleVal: Float = -1
    private var cachedScaleStr: NSAttributedString?
    private var cachedTitle: NSAttributedString?

    static let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor(calibratedWhite: 0.82, alpha: 1.0)
    ]

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds

        ctx.setFillColor(NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0).cgColor)
        ctx.fill(b)

        let peak = samplesMg.max() ?? 0
        let targetMax = max(5.0, peak * 1.25)
        if targetMax > smoothMaxMg {
            smoothMaxMg = smoothMaxMg * 0.6 + targetMax * 0.4
        } else {
            smoothMaxMg = smoothMaxMg * 0.96 + targetMax * 0.04
        }
        let maxMg = max(5.0, externalMaxMg ?? smoothMaxMg)

        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.09).cgColor)
        ctx.setLineWidth(1.0)
        for i in 1...3 {
            let y = b.height * CGFloat(i) / 4.0
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: b.width, y: y))
        }
        ctx.strokePath()

        let n = samplesMg.count
        if n > 1 {
            ctx.setStrokeColor(traceColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.beginPath()
            let stepX = b.width / CGFloat(n - 1)
            for i in 0..<n {
                let x = CGFloat(i) * stepX
                let frac = min(1.0, max(0.0, CGFloat(samplesMg[i] / maxMg)))
                let y = 4.0 + frac * (b.height - 22.0)
                if i == 0 { ctx.move(to: CGPoint(x: x, y: y)) }
                else { ctx.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.strokePath()
        }

        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(b.insetBy(dx: 0.5, dy: 0.5))

        if cachedTitle == nil || cachedTitle!.string != titleText {
            cachedTitle = NSAttributedString(string: titleText, attributes: WaveformView.labelAttrs)
        }
        cachedTitle!.draw(at: NSPoint(x: 8, y: b.height - 17))
        let rounded = (maxMg * 2).rounded() / 2
        if rounded != cachedScaleVal || cachedScaleStr == nil {
            cachedScaleVal = rounded
            cachedScaleStr = NSAttributedString(string: String(format: "Scale: 0 – %.1f mg", rounded), attributes: WaveformView.labelAttrs)
        }
        let scaleStr = cachedScaleStr!
        scaleStr.draw(at: NSPoint(x: b.width - scaleStr.size().width - 8, y: b.height - 17))
    }
}

class SpectrogramView: NSView {
    static let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
        .foregroundColor: NSColor(calibratedWhite: 0.95, alpha: 0.85)
    ]

    var columns: [[UInt8]] = []
    var sampleRate: Double = 805.0
    private var lut: [(UInt8, UInt8, UInt8)] = []
    private var rgbaBuf: [UInt8] = []
    private var cachedW = 0
    private var cachedH = 0
    private var lastColHash: Int = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildColormap()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        buildColormap()
    }

    private func buildColormap() {
        let stops: [(Double, Double, Double, Double)] = [
            (0.00, 0.04, 0.04, 0.08),
            (0.25, 0.20, 0.07, 0.42),
            (0.50, 0.58, 0.15, 0.48),
            (0.75, 0.90, 0.36, 0.20),
            (1.00, 0.99, 0.94, 0.55)
        ]
        lut = (0..<256).map { i in
            let t = Double(i) / 255.0
            var r = 0.0, g = 0.0, b = 0.0
            for s in 0..<(stops.count - 1) {
                let a = stops[s], c = stops[s + 1]
                if t >= a.0 && t <= c.0 {
                    let f = (t - a.0) / max(1e-9, c.0 - a.0)
                    r = a.1 + f * (c.1 - a.1)
                    g = a.2 + f * (c.2 - a.2)
                    b = a.3 + f * (c.3 - a.3)
                    break
                }
            }
            return (UInt8(r * 255), UInt8(g * 255), UInt8(b * 255))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        ctx.setFillColor(NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.08, alpha: 1.0).cgColor)
        ctx.fill(b)

        let w = columns.count
        let h = columns.first?.count ?? 0
        if w > 0 && h > 0 {
            if cachedW != w || cachedH != h {
                cachedW = w; cachedH = h
                rgbaBuf = [UInt8](repeating: 255, count: w * h * 4)
                for x in 0..<w {
                    let col = columns[x]
                    for bin in 0..<h {
                        let yImg = (h - 1) - bin
                        let rgb = lut[Int(col[bin])]
                        let off = (yImg * w + x) * 4
                        rgbaBuf[off] = rgb.0; rgbaBuf[off + 1] = rgb.1; rgbaBuf[off + 2] = rgb.2; rgbaBuf[off + 3] = 255
                    }
                }
            } else if let newest = columns.last {
                // Shift each row left by 1 pixel (4 bytes) and paint only the rightmost column
                rgbaBuf.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!
                    let rowBytes = w * 4
                    for yImg in 0..<h {
                        let rowPtr = base.advanced(by: yImg * rowBytes)
                        memmove(rowPtr, rowPtr.advanced(by: 4), rowBytes - 4)
                    }
                }
                for bin in 0..<h {
                    let yImg = (h - 1) - bin
                    let rgb = lut[Int(newest[bin])]
                    let off = (yImg * w + (w - 1)) * 4
                    rgbaBuf[off] = rgb.0; rgbaBuf[off + 1] = rgb.1; rgbaBuf[off + 2] = rgb.2; rgbaBuf[off + 3] = 255
                }
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            if let provider = CGDataProvider(data: Data(rgbaBuf) as CFData),
               let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: w * 4, space: cs,
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                ctx.draw(img, in: b)
            }
        }

        let nyq = max(100.0, sampleRate.isFinite ? sampleRate / 2.0 : 402.0)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.25).cgColor)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        for f in [30.0, 100.0, 300.0] {
            let y = b.height * CGFloat(f / nyq)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: b.width, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()

        for f in [30.0, 100.0, 300.0] {
            let y = b.height * CGFloat(f / nyq)
            NSAttributedString(string: "\(Int(f)) Hz", attributes: SpectrogramView.labelAttrs)
                .draw(at: NSPoint(x: 4, y: y + 2))
        }
        NSAttributedString(string: String(format: "Live Spectrogram (0 – %.0f Hz)", nyq), attributes: SpectrogramView.labelAttrs)
            .draw(at: NSPoint(x: b.width - 190, y: b.height - 16))

        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(b.insetBy(dx: 0.5, dy: 0.5))
    }
}

class BandBarsView: NSView {
    var bandMg: [Double] = [0, 0, 0, 0]
    var cleanBandMg: [Double] = [0, 0, 0, 0]
    private let labels = ["5 – 30 Hz", "30 – 100 Hz", "100 – 300 Hz", "300 – 400 Hz"]
    private let rawColors: [NSColor] = [
        NSColor(calibratedRed: 0.35, green: 0.65, blue: 0.98, alpha: 0.55),
        NSColor(calibratedRed: 0.30, green: 0.85, blue: 0.58, alpha: 0.55),
        NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.25, alpha: 0.55),
        NSColor(calibratedRed: 0.95, green: 0.38, blue: 0.45, alpha: 0.55)
    ]
    private let cleanColor = NSColor(calibratedRed: 0.30, green: 0.95, blue: 0.60, alpha: 1.0)

    static let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
        .foregroundColor: NSColor(calibratedWhite: 0.86, alpha: 1.0)
    ]
    static let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
        .foregroundColor: NSColor(calibratedWhite: 0.88, alpha: 1.0)
    ]

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        ctx.setFillColor(NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0).cgColor)
        ctx.fill(b)

        NSAttributedString(string: "Band RMS: Raw (top) vs Cleaned (green)", attributes: BandBarsView.titleAttrs)
            .draw(at: NSPoint(x: 8, y: b.height - 18))

        let topPad: CGFloat = 24
        let botPad: CGFloat = 8
        let rowH = (b.height - topPad - botPad) / 4.0

        for i in 0..<4 {
            let y = b.height - topPad - CGFloat(i + 1) * rowH + 2
            let vRaw = i < bandMg.count ? bandMg[i] : 0.0
            let vCln = i < cleanBandMg.count ? cleanBandMg[i] : 0.0
            let fRaw = max(0.0, min(1.0, (20.0 * log10(max(vRaw, 0.05)) + 26.0) / 60.0))
            let fCln = max(0.0, min(1.0, (20.0 * log10(max(vCln, 0.05)) + 26.0) / 60.0))

            NSAttributedString(string: labels[i], attributes: BandBarsView.labelAttrs)
                .draw(at: NSPoint(x: 8, y: y + rowH * 0.25))

            let barX: CGFloat = 94
            let barW = max(20, b.width - barX - 118)
            let halfH = max(5, (rowH - 10) * 0.5)

            // Raw bar (upper half)
            ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.08).cgColor)
            ctx.fill(CGRect(x: barX, y: y + halfH + 4, width: barW, height: halfH))
            ctx.setFillColor(rawColors[i].cgColor)
            ctx.fill(CGRect(x: barX, y: y + halfH + 4, width: barW * CGFloat(fRaw), height: halfH))

            // Cleaned bar (lower half)
            ctx.setFillColor(NSColor(calibratedWhite: 1.0, alpha: 0.06).cgColor)
            ctx.fill(CGRect(x: barX, y: y + 2, width: barW, height: halfH))
            ctx.setFillColor(cleanColor.cgColor)
            ctx.fill(CGRect(x: barX, y: y + 2, width: barW * CGFloat(fCln), height: halfH))

            let valStr = String(format: "%4.2f→%4.2fmg", vRaw, vCln)
            NSAttributedString(string: valStr, attributes: BandBarsView.labelAttrs)
                .draw(at: NSPoint(x: barX + barW + 6, y: y + rowH * 0.25))
        }

        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(b.insetBy(dx: 0.5, dy: 0.5))
    }
}

class MeterBarView: NSView {
    var score: Double = 0.0
    var detected: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        ctx.setFillColor(NSColor(calibratedWhite: 0.14, alpha: 1.0).cgColor)
        ctx.fill(b)

        let frac = CGFloat(max(0.0, min(1.0, score)))
        let fillColor = detected
            ? NSColor(calibratedRed: 0.20, green: 0.88, blue: 0.45, alpha: 1.0)
            : (score > 0.30
               ? NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.20, alpha: 1.0)
               : NSColor(calibratedRed: 0.30, green: 0.62, blue: 0.92, alpha: 1.0))

        ctx.setFillColor(fillColor.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: b.width * frac, height: b.height))

        let tx = b.width * 0.55
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: tx, y: 0))
        ctx.addLine(to: CGPoint(x: tx, y: b.height))
        ctx.strokePath()

        ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.2).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(b.insetBy(dx: 0.5, dy: 0.5))
    }
}
