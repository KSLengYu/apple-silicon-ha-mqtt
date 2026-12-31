import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Deterministic macOS icon generator & validator for apple-silicon-ha-mqtt (#2A Classic ECG).
// Produces:
//   - brand/trayTemplate.png     (18x16 px, 1x, pure #000000 + alpha, transparent bg)
//   - brand/trayTemplate@2x.png  (36x32 px, 2x, independently rasterized, pure #000000 + alpha)
//   - brand/icon-1024.png        (1024x1024 px, RGBA, Apple 824x824 centered squircle w/ 100px margin)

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

func rgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    CGColor(
        red: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: alpha
    )
}

func renderTrayIcon(scale: CGFloat) -> CGImage {
    // 18x16 pt frameless single pulse line, independently rasterized per scale
    let w = Int(18.0 * scale)
    let h = Int(16.0 * scale)
    let ctx = makeRGBAContext(width: w, height: h)

    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: scale, y: -scale)

    ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    ctx.setLineWidth(scale >= 2.0 ? 1.65 : 1.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.beginPath()
    ctx.move(to: CGPoint(x: 1.8, y: 8.4))
    ctx.addLine(to: CGPoint(x: 4.8, y: 8.4))
    ctx.addLine(to: CGPoint(x: 6.8, y: 3.2))
    ctx.addLine(to: CGPoint(x: 10.2, y: 12.8))
    ctx.addLine(to: CGPoint(x: 12.4, y: 8.4))
    ctx.addLine(to: CGPoint(x: 16.2, y: 8.4))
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

    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: 1, y: -1)

    // Apple macOS icon template: 824x824 centered squircle with 100px transparent margin
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft grounded drop shadow strictly inside the 100px margin
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 28, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.24))
    ctx.addPath(bodyPath)
    ctx.setFillColor(rgb(0x1C1C1E))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // Clean Apple light stone matte surface (#FAFAFC -> #EAEAEF)
    let grad = CGGradient(colorsSpace: cs, colors: [rgb(0xFAFAFC), rgb(0xEAEAEF)] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])

    // Subtle dark hairline inner rim
    ctx.addPath(bodyPath.copy(strokingWithWidth: 3.0, lineCap: .round, lineJoin: .round, miterLimit: 4))
    ctx.setFillColor(rgb(0x000000, alpha: 0.08))
    ctx.fillPath()

    // Bold charcoal ECG polyline (#1C1C1E)
    ctx.setStrokeColor(rgb(0x1C1C1E))
    ctx.setLineWidth(54)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: 248, y: 528))
    ctx.addLine(to: CGPoint(x: 344, y: 528))
    ctx.addLine(to: CGPoint(x: 418, y: 344))
    ctx.addLine(to: CGPoint(x: 530, y: 690))
    ctx.addLine(to: CGPoint(x: 616, y: 528))
    ctx.addLine(to: CGPoint(x: 678, y: 528))
    ctx.strokePath()

    // Calm Apple signal green endpoint dot (#30D158)
    let dr: CGFloat = 34
    ctx.setFillColor(rgb(0x30D158))
    ctx.addEllipse(in: CGRect(x: 758 - dr, y: 528 - dr, width: dr * 2, height: dr * 2))
    ctx.fillPath()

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
    for (cx, cy) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
        let alpha = rep.colorAt(x: cx, y: cy)?.alphaComponent ?? 1.0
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
        if opaquePixels == 0 || nonBlack > 0 {
            fputs("FAIL: \(path) visible=\(opaquePixels) nonBlack=\(nonBlack)\n", stderr)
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
    print("Generated #2A icons in \(baseDir)")
}

let ok1 = verifyPNG(path: tray1xPath, expectedW: 18, expectedH: 16, checkTemplateBlack: true)
let ok2 = verifyPNG(path: tray2xPath, expectedW: 36, expectedH: 32, checkTemplateBlack: true)
let ok3 = verifyPNG(path: appIconPath, expectedW: 1024, expectedH: 1024, checkTemplateBlack: false)

if !(ok1 && ok2 && ok3) {
    exit(1)
}
