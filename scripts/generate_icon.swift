#!/usr/bin/env swift
// Generuje ikonę Most: czarne tło, fioletowy łuk mostu łączący dwa świecące punkty (dwa komputery).
// Użycie: swift scripts/generate_icon.swift Most/Resources/Assets.xcassets/AppIcon.appiconset [docs/logo.png]
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func render(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let inset = s * 0.098
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shape = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.225, cornerHeight: rect.width * 0.225, transform: nil)
    ctx.addPath(shape)
    ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [color(0x16102A), color(0x000000)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])

    let w = rect.width
    let left = CGPoint(x: rect.minX + w * 0.20, y: rect.minY + w * 0.36)
    let right = CGPoint(x: rect.maxX - w * 0.20, y: rect.minY + w * 0.36)
    let top = rect.minY + w * 0.74

    // Jezdnia.
    ctx.setStrokeColor(color(0xB79CFF, 0.35))
    ctx.setLineWidth(s * 0.014)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: left.x - w * 0.06, y: left.y))
    ctx.addLine(to: CGPoint(x: right.x + w * 0.06, y: right.y))
    ctx.strokePath()

    // Wieszaki (punkty łuku: krzywa kwadratowa ma wierzchołek w połowie drogi do punktu kontrolnego).
    ctx.setStrokeColor(color(0xB79CFF, 0.30))
    ctx.setLineWidth(s * 0.008)
    for i in 1..<8 {
        let t = CGFloat(i) / 8
        let x = left.x + (right.x - left.x) * t
        let y = left.y + (top - left.y) * 4 * t * (1 - t)
        ctx.move(to: CGPoint(x: x, y: left.y))
        ctx.addLine(to: CGPoint(x: x, y: y))
    }
    ctx.strokePath()

    // Łuk z poświatą i gradientem.
    let arc = CGMutablePath()
    arc.move(to: left)
    arc.addQuadCurve(to: right, control: CGPoint(x: (left.x + right.x) / 2, y: top + (top - left.y)))
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.05, color: color(0x8B5CF6, 0.9))
    ctx.setStrokeColor(color(0xB79CFF))
    ctx.setLineWidth(s * 0.055)
    ctx.addPath(arc)
    ctx.strokePath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(arc)
    ctx.setLineWidth(s * 0.055)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [color(0x6A3CF0), color(0xE9DDFF), color(0x6A3CF0)] as CFArray,
                                      locations: [0, 0.5, 1])!,
                           start: CGPoint(x: left.x, y: 0), end: CGPoint(x: right.x, y: 0), options: [])
    ctx.restoreGState()

    // Dwa świecące punkty — dwa komputery.
    for point in [left, right] {
        let r = w * 0.075
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: s * 0.06, color: color(0x8B5CF6, 1))
        ctx.setFillColor(color(0xB79CFF))
        ctx.fillEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
        ctx.clip()
        ctx.drawRadialGradient(CGGradient(colorsSpace: space, colors: [color(0xF3EDFF), color(0xB79CFF), color(0x6A3CF0)] as CFArray,
                                          locations: [0, 0.5, 1])!,
                               startCenter: CGPoint(x: point.x - r * 0.3, y: point.y + r * 0.3), startRadius: 0,
                               endCenter: point, endRadius: r, options: [])
        ctx.restoreGState()
    }
    return ctx.makeImage()!
}

func write(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32), ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256), ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, size) in sizes { write(render(size: size), to: output.appending(path: name)) }
if CommandLine.arguments.count > 2 { write(render(size: 1024), to: URL(fileURLWithPath: CommandLine.arguments[2])) }
print("Ikony zapisane w \(output.path)")
