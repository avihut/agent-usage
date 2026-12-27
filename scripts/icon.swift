#!/usr/bin/env swift
// Renders the app icon — the "layers" mark: the activity chart's column, split
// by model, as the whole tile. It fills from the bottom, one layer per model,
// and the empty ground above is what's left of the limit — into an .iconset
// directory of PNGs. The mark lives in code so the repo stays asset-free and
// the icon diffs like everything else.
//
// Usage: swift scripts/icon.swift [output.iconset]

import CoreGraphics
import Foundation
import ImageIO

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: srgb,
        components: [
            CGFloat((hex >> 16) & 0xFF) / 255,
            CGFloat((hex >> 8) & 0xFF) / 255,
            CGFloat(hex & 0xFF) / 255,
            alpha,
        ])!
}

/// The part of the limit that's left.
let ground = rgba(0x1E3A34)
let tileEdge = rgba(0xFFFFFF, 0.09)
let shadowInk = rgba(0x000000, 0.30)

/// A layer's upper edge, left to right: cut by hand, never quite level, and
/// each one ends higher than it starts, because usage only goes up. A layer
/// reaches down to the tile's bottom; the next one covers its lower part.
struct Layer {
    let left: CGFloat
    let middle: CGFloat
    let right: CGFloat
    let ink: CGColor
}

let layers = [
    Layer(left: 190, middle: 178, right: 158, ink: rgba(0x93B7A0)),
    Layer(left: 262, middle: 268, right: 250, ink: rgba(0xE9A93A)),
    Layer(left: 384, middle: 368, right: 362, ink: rgba(0xF0EADC)),
]

// Geometry lives in the concept's 512-pt design space; the 440-pt tile maps
// onto Apple's 824-pt icon grid of a 1024 canvas, which lands the tile's
// 99-pt corner on the canonical 185.4-pt macOS radius.
let canvas: CGFloat = 1024
let gridScale: CGFloat = 824.0 / 440.0
let gridOffset: CGFloat = 100 - 36 * gridScale

/// The same drawing at every size: three wide layers survive 16 px as they are.
struct Mark {
    func draw(in ctx: CGContext, pixels: Int) {
        let px = CGFloat(pixels)
        // Flip to y-down so coordinates match the design space verbatim.
        ctx.translateBy(x: 0, y: px)
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: px / canvas, y: px / canvas)
        ctx.translateBy(x: gridOffset, y: gridOffset)
        ctx.scaleBy(x: gridScale, y: gridScale)

        let tile = CGPath(
            roundedRect: CGRect(x: 36, y: 36, width: 440, height: 440),
            cornerWidth: 99, cornerHeight: 99, transform: nil)

        // The shadow's offset/blur live in base (device) space, hence px/canvas.
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -12 * px / canvas),
            blur: 24 * px / canvas, color: shadowInk)
        ctx.addPath(tile)
        ctx.setFillColor(ground)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(tile)
        ctx.setStrokeColor(tileEdge)
        ctx.setLineWidth(2)
        ctx.strokePath()

        ctx.saveGState()
        ctx.addPath(tile)
        ctx.clip()
        for layer in layers { fill(layer, in: ctx) }
        ctx.restoreGState()
    }

    private func fill(_ layer: Layer, in ctx: CGContext) {
        // Both ends lie outside the tile, so the clip cuts them clean.
        let (left, middle, right) = (layer.left, layer.middle, layer.right)
        let rise = right - left
        let edge = CGMutablePath()
        edge.move(to: CGPoint(x: 20, y: left))
        edge.addCurve(
            to: CGPoint(x: 262, y: middle),
            control1: CGPoint(x: 96, y: left + (middle - left) * 0.1),
            control2: CGPoint(x: 186, y: middle - rise * 0.18))
        edge.addCurve(
            to: CGPoint(x: 500, y: right),
            control1: CGPoint(x: 344, y: middle + rise * 0.2),
            control2: CGPoint(x: 420, y: right - (right - middle) * 0.1))
        edge.addLine(to: CGPoint(x: 500, y: 500))
        edge.addLine(to: CGPoint(x: 20, y: 500))
        edge.closeSubpath()
        ctx.addPath(edge)
        ctx.setFillColor(layer.ink)
        ctx.fillPath()
    }
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    Mark().draw(in: ctx, pixels: pixels)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("PNG write failed: \(url.path)") }
}

let ladder: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

let outDir = URL(
    fileURLWithPath: CommandLine.arguments.count > 1
        ? CommandLine.arguments[1] : "AppIcon.iconset")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
for rung in ladder {
    writePNG(render(pixels: rung.pixels), to: outDir.appendingPathComponent("\(rung.name).png"))
}
print("Rendered \(ladder.count) sizes into \(outDir.path)")
