// Draws the DroidMount app icon with CoreGraphics and writes an .iconset folder.
//
// Usage:
//   swift tool/make_icon.swift <out.iconset dir>
//   iconutil -c icns <out.iconset dir> -o app/Resources/AppIcon.icns
//
// No downloads and no third-party assets: every shape is drawn here.
import CoreGraphics
import Foundation
import ImageIO

// Design grid: 1024 x 1024 units, top-left origin (macOS app-icon template).
let grid: CGFloat = 1024
let body = CGRect(x: 100, y: 100, width: 824, height: 824)  // standard macOS inset
let cornerRatio: CGFloat = 0.2237                             // standard macOS corner radius

let greenTop: UInt32 = 0x3DDC84
let greenBottom: UInt32 = 0x1E9E5A

func rgb(_ hex: UInt32) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255
    let g = CGFloat((hex >> 8) & 0xFF) / 255
    let b = CGFloat(hex & 0xFF) / 255
    return CGColor(red: r, green: g, blue: b, alpha: 1)
}

func drawIcon(px: Int) -> CGImage? {
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                              bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return nil
    }
    let scale = CGFloat(px) / grid
    // Map grid units to pixels with a top-left origin.
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: scale, y: -scale)

    // Rounded-square body with a soft drop shadow (shadow offsets are in device pixels).
    let radius = body.width * cornerRatio
    let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -CGFloat(px) * 0.012),
                  blur: CGFloat(px) * 0.025,
                  color: CGColor(gray: 0, alpha: 0.28))
    ctx.addPath(bodyPath)
    ctx.setFillColor(rgb(greenBottom))
    ctx.fillPath()
    ctx.restoreGState()

    // Vertical green gradient, clipped to the body.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let green = CGGradient(colorsSpace: cs, colors: [rgb(greenTop), rgb(greenBottom)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(green, start: CGPoint(x: 0, y: body.minY),
                           end: CGPoint(x: 0, y: body.maxY), options: [])
    // Faint top highlight for depth.
    let shine = CGGradient(colorsSpace: cs,
                           colors: [CGColor(gray: 1, alpha: 0.16), CGColor(gray: 1, alpha: 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(shine, start: CGPoint(x: 0, y: body.minY),
                           end: CGPoint(x: 0, y: body.minY + body.height * 0.5), options: [])
    ctx.restoreGState()

    // Heavier strokes at small sizes so the mark stays legible at 16 px.
    let small = px <= 64
    let strokeScale: CGFloat = small ? 1.8 : 1.0

    ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Phone outline.
    let phoneStroke: CGFloat = 40 * strokeScale
    let phoneOuter = CGRect(x: 362, y: 232, width: 300, height: 560)
    let phoneRect = phoneOuter.insetBy(dx: phoneStroke / 2, dy: phoneStroke / 2)
    let phoneRadius = max(8, 64 - phoneStroke / 2)
    ctx.setLineWidth(phoneStroke)
    ctx.addPath(CGPath(roundedRect: phoneRect, cornerWidth: phoneRadius,
                       cornerHeight: phoneRadius, transform: nil))
    ctx.strokePath()

    // Speaker slot, only at sizes where it can be seen.
    if !small {
        ctx.setLineWidth(20)
        ctx.move(to: CGPoint(x: 482, y: 290))
        ctx.addLine(to: CGPoint(x: 542, y: 290))
        ctx.strokePath()
    }

    // Download arrow inside the screen: stem, chevron and base bar (drive mark).
    let arrowStroke: CGFloat = 36 * (small ? 1.5 : 1.0)
    ctx.setLineWidth(arrowStroke)
    ctx.move(to: CGPoint(x: 512, y: 372))
    ctx.addLine(to: CGPoint(x: 512, y: 548))
    ctx.move(to: CGPoint(x: 444, y: 480))
    ctx.addLine(to: CGPoint(x: 512, y: 548))
    ctx.addLine(to: CGPoint(x: 580, y: 480))
    ctx.move(to: CGPoint(x: 436, y: 652))
    ctx.addLine(to: CGPoint(x: 588, y: 652))
    ctx.strokePath()

    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write("usage: swift tool/make_icon.swift <out.iconset dir>\n".data(using: .utf8)!)
    exit(2)
}
let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// iconutil naming: <name>_<w>x<w>[@2x].png, pixel sizes 16 .. 1024.
let entries: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for entry in entries {
    guard let image = drawIcon(px: entry.px),
          writePNG(image, to: outDir.appendingPathComponent(entry.name)) else {
        FileHandle.standardError.write("failed to write \(entry.name)\n".data(using: .utf8)!)
        exit(1)
    }
}
print("Wrote \(entries.count) PNGs to \(outDir.path)")
