// Renders Lifeboat's app icon: a white lifebuoy ring on a rounded square
// filled with a warm gradient, drawn with CoreGraphics (no image assets).
// The other styles were the alternatives considered; build.sh uses the
// default.
//
//   swift app/Icon/make-icon.swift [--style classic|gradient|light|white] <folder>.iconset
//   iconutil -c icns <folder>.iconset -o AppIcon.icns
//
// Geometry follows the macOS (Big Sur and later) icon grid: on a 1024 canvas
// the shape is 824 x 824, centred, with a soft shadow below it.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

/// The rounded square: corners of 22.5% of its side, as in the macOS grid.
func tileShape(_ r: CGRect) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: r.width * 0.225, cornerHeight: r.height * 0.225, transform: nil)
}

/// One band of the ring, between two angles (degrees).
func band(_ c: CGPoint, _ outer: CGFloat, _ inner: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let (a0, a1) = (from * .pi / 180, to * .pi / 180)
    p.addArc(center: c, radius: outer, startAngle: a0, endAngle: a1, clockwise: false)
    p.addArc(center: c, radius: inner, startAngle: a1, endAngle: a0, clockwise: true)
    p.closeSubpath()
    return p
}

/// classic: red and white ring on deep blue. gradient: warm gradient ring
/// on deep navy. light: the same ring on off-white. white: white ring on a
/// warm gradient tile.
enum Style: String { case classic, gradient, light, white }

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let warm = CGGradient(colorsSpace: sRGB,
                      colors: [rgb(0xFF8A5B), rgb(0xFF4F8B), rgb(0x9D5CFF), rgb(0x4C7DFF)] as CFArray,
                      locations: [0, 0.35, 0.68, 1])!

func render(_ px: Int, _ style: Style) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(px) / 1024
    ctx.scaleBy(x: k, y: k)
    let box = CGRect(x: 100, y: 100, width: 824, height: 824)

    // The tile, with its shadow, then its fill.
    let tile = tileShape(box)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k, color: rgb(0x000000, 0.35))
    ctx.addPath(tile)
    ctx.setFillColor(rgb(0x808080))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let (top, bottom): (UInt32, UInt32)
    switch style {
    case .classic: (top, bottom) = (0x1452B8, 0x0A2F73)
    case .gradient: (top, bottom) = (0x232B5C, 0x0E1330)
    case .light: (top, bottom) = (0xFBF8F3, 0xECE6DD)
    case .white: (top, bottom) = (0, 0)
    }
    if style == .white {
        ctx.drawLinearGradient(warm, start: CGPoint(x: box.minX, y: box.maxY),
                               end: CGPoint(x: box.maxX, y: box.minY), options: [])
    } else {
        let shade = CGGradient(colorsSpace: sRGB, colors: [rgb(top), rgb(bottom)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(shade, start: CGPoint(x: 512, y: box.maxY), end: CGPoint(x: 512, y: box.minY), options: [])
    }
    ctx.restoreGState()

    // The lifebuoy, with a soft shadow on the tile.
    let c = CGPoint(x: 512, y: 512)
    let (outer, inner): (CGFloat, CGFloat) = (300, 150)
    let ring = CGMutablePath()
    ring.addEllipse(in: CGRect(x: c.x - outer, y: c.y - outer, width: 2 * outer, height: 2 * outer))
    ring.addEllipse(in: CGRect(x: c.x - inner, y: c.y - inner, width: 2 * inner, height: 2 * inner))
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * k), blur: 18 * k,
                  color: rgb(0x000000, style == .light ? 0.18 : 0.3))
    ctx.addPath(ring)
    ctx.setFillColor(rgb(0xFFFFFF))
    ctx.fillPath(using: .evenOdd)
    ctx.restoreGState()
    switch style {
    case .classic:
        // Four red bands on white.
        for start in stride(from: 22.5 as CGFloat, to: 360, by: 90) {
            ctx.addPath(band(c, outer, inner, start, start + 45))
            ctx.setFillColor(rgb(0xE0312B))
            ctx.fillPath()
        }
    case .gradient, .light:
        // A warm diagonal gradient across the ring (coral, pink, violet,
        // blue), with four white rope wraps.
        ctx.saveGState()
        ctx.addPath(ring)
        ctx.clip(using: .evenOdd)
        ctx.drawLinearGradient(warm, start: CGPoint(x: c.x - outer, y: c.y + outer),
                               end: CGPoint(x: c.x + outer, y: c.y - outer), options: [])
        ctx.restoreGState()
        for mid in stride(from: 45 as CGFloat, to: 360, by: 90) {
            ctx.addPath(band(c, outer + 1, inner - 1, mid - 6, mid + 6))
            ctx.setFillColor(rgb(0xFFFFFF))
            ctx.fillPath()
        }
    case .white:
        // A white ring; its four bands let a little of the tile show.
        for start in stride(from: 22.5 as CGFloat, to: 360, by: 90) {
            ctx.saveGState()
            ctx.addPath(band(c, outer + 1, inner - 1, start, start + 45))
            ctx.clip()
            ctx.setBlendMode(.copy)
            ctx.drawLinearGradient(warm, start: CGPoint(x: box.minX, y: box.maxY),
                                   end: CGPoint(x: box.maxX, y: box.minY), options: [])
            ctx.setBlendMode(.normal)
            ctx.addPath(band(c, outer + 1, inner - 1, start, start + 45))
            ctx.setFillColor(rgb(0xFFFFFF, 0.55))
            ctx.fillPath()
            ctx.restoreGState()
        }
    }
    return ctx.makeImage()!
}

var args = Array(CommandLine.arguments.dropFirst())
var style = Style.white
if args.count == 3, args[0] == "--style", let s = Style(rawValue: args[1]) { style = s; args.removeFirst(2) }
guard args.count == 1, args[0].hasSuffix(".iconset") else {
    FileHandle.standardError.write(Data("usage: make-icon.swift [--style classic|gradient|light|white] <folder>.iconset\n".utf8))
    exit(2)
}
let folder = URL(fileURLWithPath: args[0], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        let dest = CGImageDestinationCreateWithURL(folder.appendingPathComponent(name) as CFURL,
                                                   UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, render(size * scale, style), nil)
        guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(name)") }
    }
}
print("Wrote \(folder.path)")
