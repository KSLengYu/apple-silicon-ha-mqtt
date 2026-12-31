import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Deterministic macOS icon generator & validator for apple-silicon-ha-mqtt.
// Produces:
//   - brand/trayTemplate.png     (18x16 px, 1x, pure #000000 + alpha, transparent bg)
//   - brand/trayTemplate@2x.png  (36x32 px, 2x, independently rasterized, pure #000000 + alpha)
//   - brand/icon-1024.png        (1024x1024 px, RGBA, Apple 824x824 centered squircle w/ margin)

let args = CommandLine.arguments
let verifyOnly = args.contains("--verify")
let baseDir: String
if let idx = args.firstIndex(of: "--out"), idx + 1 < args.count {
    baseDir = args[idx + 1]
} else {
    baseDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("brand")
        .path
}

let fm = FileManager.default
try? fm.createDirectory(atPath: baseDir, withIntermediateDirectories: true)

func makeRGBAContext(width: Int, height: Int) -> CGContext {
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext \(width)x\(height)")
    }
    ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    return ctx
}

func savePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Failed to create PNG destination: \(path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    if !CGImageDestinationFinalize(dest) {
        fatalError("Failed to finalize PNG: \(path)")
    }
}

func enforcePureBlackTemplate(_ ctx: CGContext) {
    guard let ptr = ctx.data else { return }
    let count = ctx.width * ctx.height
    let buf = ptr.bindMemory(to: UInt8.self, capacity: count * 4)
    for i in 0..<count {
        let base = i * 4
        let a = buf[base + 3]
        buf[base + 0] = 0
        buf[base + 1] = 0
        buf[base + 2] = 0
        buf[base + 3] = a
    }
}

func renderTrayIcon(scale: CGFloat) -> CGImage {
    // 18x16 pt logical canvas, independently rasterized per scale (never downscaled from 2x)
    let w = Int(18.0 * scale)
    let h = Int(16.0 * scale)
    let ctx = makeRGBAContext(width: w, height: h)

    // Flip to top-left origin to match tray.svg coordinates
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)

    ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Slightly crisper stroke width tuned per scale
    let frameStroke: CGFloat = scale >= 2.0 ? 1.45 : 1.35
    let pinStroke: CGFloat = scale >= 2.0 ? 1.35 : 1.25
    let waveStroke: CGFloat = scale >= 2.0 ? 1.35 : 1.25

    // Chip body
    let bodyRect = CGRect(x: 3.5, y: 2.5, width: 11.0, height: 11.0)
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: 2.3, cornerHeight: 2.3, transform: nil)
    ctx.setLineWidth(frameStroke)
    ctx.addPath(bodyPath)
    ctx.strokePath()

    // Pins
    ctx.setLineWidth(pinStroke)
    let pins: [(CGPoint, CGPoint)] = [
        (CGPoint(x: 6.5, y: 0.9), CGPoint(x: 6.5, y: 2.5)),
        (CGPoint(x: 11.5, y: 0.9), CGPoint(x: 11.5, y: 2.5)),
        (CGPoint(x: 6.5, y: 13.5), CGPoint(x: 6.5, y: 15.1)),
        (CGPoint(x: 11.5, y: 13.5), CGPoint(x: 11.5, y: 15.1)),
        (CGPoint(x: 1.9, y: 5.5), CGPoint(x: 3.5, y: 5.5)),
        (CGPoint(x: 1.9, y: 10.5), CGPoint(x: 3.5, y: 10.5)),
        (CGPoint(x: 14.5, y: 5.5), CGPoint(x: 16.1, y: 5.5)),
        (CGPoint(x: 14.5, y: 10.5), CGPoint(x: 16.1, y: 10.5)),
    ]
    for (p0, p1) in pins {
        ctx.beginPath()
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()
    }

    // Telemetry pulse waveform inside die
    ctx.setLineWidth(waveStroke)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: 5.6, y: 8.1))
    ctx.addLine(to: CGPoint(x: 7.1, y: 8.1))
    ctx.addLine(to: CGPoint(x: 8.2, y: 5.3))
    ctx.addLine(to: CGPoint(x: 9.8, y: 10.7))
    ctx.addLine(to: CGPoint(x: 10.9, y: 8.1))
    ctx.addLine(to: CGPoint(x: 12.4, y: 8.1))
    ctx.strokePath()

    enforcePureBlackTemplate(ctx)
    guard let img = ctx.makeImage() else {
        fatalError("Failed to make tray image at scale \(scale)")
    }
    return img
}

func renderAppIcon1024() -> CGImage {
    let size = 1024
    let ctx = makeRGBAContext(width: size, height: size)
    let cs = CGColorSpaceCreateDeviceRGB()

    // Flip Y so layout matches top-down design grid
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: 1, y: -1)

    // Apple macOS icon grid: 824x824 centered squircle with 100px transparent margin
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let radius: CGFloat = 185
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft outer drop shadow staying within the 100px margin
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34))
    ctx.addPath(bodyPath)
    ctx.setFillColor(CGColor(red: 0.04, green: 0.14, blue: 0.28, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle body
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // Background gradient: deep midnight slate -> Apple Ice Blue (#0A84FF)
    let gradColors = [
        CGColor(red: 0.06, green: 0.11, blue: 0.22, alpha: 1.0),
        CGColor(red: 0.04, green: 0.29, blue: 0.58, alpha: 1.0),
        CGColor(red: 0.039, green: 0.518, blue: 1.0, alpha: 1.0),
    ] as CFArray
    let locs: [CGFloat] = [0.0, 0.56, 1.0]
    if let bgGrad = CGGradient(colorsSpace: cs, colors: gradColors, locations: locs) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 120, y: 100),
            end: CGPoint(x: 904, y: 924),
            options: []
        )
    }

    // Subtle radial specular highlight near top-left
    let glowColors = [
        CGColor(red: 0.36, green: 0.72, blue: 1.0, alpha: 0.36),
        CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: 340, y: 240),
            startRadius: 0,
            endCenter: CGPoint(x: 340, y: 240),
            endRadius: 520,
            options: []
        )
    }

    // Subtle inner rim highlight
    ctx.addPath(bodyPath.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 4))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.fillPath()

    // Pins around the silicon die
    let pinColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.88)
    ctx.setFillColor(pinColor)
    let dieRect = CGRect(x: 292, y: 292, width: 440, height: 440)
    let pinPositions: [CGFloat] = [368, 456, 544, 632]
    let pinLen: CGFloat = 56
    let pinThick: CGFloat = 24
    for pos in pinPositions {
        // Top & bottom
        ctx.addPath(CGPath(roundedRect: CGRect(x: pos - pinThick / 2, y: dieRect.minY - pinLen + 6, width: pinThick, height: pinLen), cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.addPath(CGPath(roundedRect: CGRect(x: pos - pinThick / 2, y: dieRect.maxY - 6, width: pinThick, height: pinLen), cornerWidth: 12, cornerHeight: 12, transform: nil))
        // Left & right
        ctx.addPath(CGPath(roundedRect: CGRect(x: dieRect.minX - pinLen + 6, y: pos - pinThick / 2, width: pinLen, height: pinThick), cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.addPath(CGPath(roundedRect: CGRect(x: dieRect.maxX - 6, y: pos - pinThick / 2, width: pinLen, height: pinThick), cornerWidth: 12, cornerHeight: 12, transform: nil))
    }
    ctx.fillPath()

    // Die body shadow + translucent white frosted plate
    let diePath = CGPath(roundedRect: dieRect, cornerWidth: 92, cornerHeight: 92, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: CGColor(red: 0, green: 0.05, blue: 0.16, alpha: 0.42))
    ctx.addPath(diePath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Die inner dark chamber
    let innerRect = dieRect.insetBy(dx: 38, dy: 38)
    let innerPath = CGPath(roundedRect: innerRect, cornerWidth: 62, cornerHeight: 62, transform: nil)
    ctx.saveGState()
    ctx.addPath(innerPath)
    ctx.clip()
    let innerColors = [
        CGColor(red: 0.05, green: 0.13, blue: 0.25, alpha: 1.0),
        CGColor(red: 0.04, green: 0.22, blue: 0.46, alpha: 1.0),
    ] as CFArray
    if let innerGrad = CGGradient(colorsSpace: cs, colors: innerColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(innerGrad, start: CGPoint(x: innerRect.minX, y: innerRect.minY), end: CGPoint(x: innerRect.maxX, y: innerRect.maxY), options: [])
    }
    ctx.restoreGState()

    // Crisp telemetry pulse waveform in Apple Ice Blue glow + white core
    let pulse = CGMutablePath()
    pulse.move(to: CGPoint(x: 374, y: 522))
    pulse.addLine(to: CGPoint(x: 438, y: 522))
    pulse.addLine(to: CGPoint(x: 484, y: 406))
    pulse.addLine(to: CGPoint(x: 544, y: 622))
    pulse.addLine(to: CGPoint(x: 588, y: 522))
    pulse.addLine(to: CGPoint(x: 650, y: 522))

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 20, color: CGColor(red: 0.22, green: 0.68, blue: 1.0, alpha: 0.85))
    ctx.addPath(pulse)
    ctx.setStrokeColor(CGColor(red: 0.35, green: 0.78, blue: 1.0, alpha: 1.0))
    ctx.setLineWidth(42)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.addPath(pulse)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1.0))
    ctx.setLineWidth(24)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    ctx.restoreGState()

    guard let img = ctx.makeImage() else {
        fatalError("Failed to make 1024 app icon")
    }
    return img
}

func verifyPNG(path: String, expectedW: Int, expectedH: Int, checkTemplateBlack: Bool) -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let rep = NSBitmapImageRep(data: data) else {
        fputs("FAIL: cannot read \(path)\n", stderr)
        return false
    }
    let w = rep.pixelsWide
    let h = rep.pixelsHigh
    if w != expectedW || h != expectedH {
        fputs("FAIL: \(path) size \(w)x\(h), expected \(expectedW)x\(expectedH)\n", stderr)
        return false
    }
    if !rep.hasAlpha {
        fputs("FAIL: \(path) missing alpha channel\n", stderr)
        return false
    }
    let corners = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)]
    for (cx, cy) in corners {
        let px = rep.colorAt(x: cx, y: cy)
        let alpha = px?.alphaComponent ?? 1.0
        if alpha > 0.001 {
            fputs("FAIL: \(path) corner (\(cx),\(cy)) alpha=\(alpha), expected 0\n", stderr)
            return false
        }
    }
    if checkTemplateBlack {
        var nonBlack = 0
        var opaquePixels = 0
        for y in 0..<h {
            for x in 0..<w {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if c.alphaComponent > 0.001 {
                    opaquePixels += 1
                    if c.redComponent > 0.01 || c.greenComponent > 0.01 || c.blueComponent > 0.01 {
                        nonBlack += 1
                    }
                }
            }
        }
        if opaquePixels == 0 {
            fputs("FAIL: \(path) has zero visible pixels\n", stderr)
            return false
        }
        if nonBlack > 0 {
            fputs("FAIL: \(path) has \(nonBlack) non-black visible pixels\n", stderr)
            return false
        }
        print("PASS: \(URL(fileURLWithPath: path).lastPathComponent) \(w)x\(h) alpha=yes corners=0 nonBlack=0 visible=\(opaquePixels)")
    } else {
        print("PASS: \(URL(fileURLWithPath: path).lastPathComponent) \(w)x\(h) alpha=yes corners=0")
    }
    return true
}

let tray1xPath = "\(baseDir)/trayTemplate.png"
let tray2xPath = "\(baseDir)/trayTemplate@2x.png"
let appIconPath = "\(baseDir)/icon-1024.png"

if !verifyOnly {
    savePNG(renderTrayIcon(scale: 1.0), to: tray1xPath)
    savePNG(renderTrayIcon(scale: 2.0), to: tray2xPath)
    savePNG(renderAppIcon1024(), to: appIconPath)
    print("Generated icons in \(baseDir)")
}

let ok1 = verifyPNG(path: tray1xPath, expectedW: 18, expectedH: 16, checkTemplateBlack: true)
let ok2 = verifyPNG(path: tray2xPath, expectedW: 36, expectedH: 32, checkTemplateBlack: true)
let ok3 = verifyPNG(path: appIconPath, expectedW: 1024, expectedH: 1024, checkTemplateBlack: false)

if !(ok1 && ok2 && ok3) {
    exit(1)
}
