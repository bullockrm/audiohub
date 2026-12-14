// Renders AudioHub's app icon at 1024 px: three mixer faders over an EQ curve, macOS icon shape.
// Usage: swift scripts/icon/make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.dropFirst().first ?? "icon.png"

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Apple's macOS grid: an 824 pt body centred on 1024, corner radius ~185, soft drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(shape)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor(red: 0.20, green: 0.17, blue: 0.42, alpha: 1).cgColor,
    NSColor(red: 0.06, green: 0.06, blue: 0.14, alpha: 1).cgColor,
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// EQ curve glowing behind the faders.
let curve = CGMutablePath()
curve.move(to: CGPoint(x: 100, y: 430))
curve.addCurve(to: CGPoint(x: 512, y: 560), control1: CGPoint(x: 260, y: 430), control2: CGPoint(x: 330, y: 640))
curve.addCurve(to: CGPoint(x: 924, y: 470), control1: CGPoint(x: 700, y: 470), control2: CGPoint(x: 780, y: 380))
ctx.setLineCap(.round)
ctx.addPath(curve)
ctx.setStrokeColor(NSColor(red: 0.35, green: 0.85, blue: 1.0, alpha: 0.22).cgColor)
ctx.setLineWidth(46)
ctx.strokePath()
ctx.addPath(curve)
ctx.setStrokeColor(NSColor(red: 0.45, green: 0.90, blue: 1.0, alpha: 0.9).cgColor)
ctx.setLineWidth(12)
ctx.strokePath()

// Three faders: slot, then a knob at different heights.
let xs: [CGFloat] = [322, 512, 702]
let knobs: [CGFloat] = [640, 400, 560]
let colors: [NSColor] = [
    NSColor(red: 1.00, green: 0.42, blue: 0.45, alpha: 1),
    NSColor(red: 0.40, green: 0.85, blue: 0.55, alpha: 1),
    NSColor(red: 1.00, green: 0.78, blue: 0.30, alpha: 1),
]
for (i, x) in xs.enumerated() {
    let slot = CGRect(x: x - 14, y: 230, width: 28, height: 564)
    ctx.addPath(CGPath(roundedRect: slot, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.16).cgColor)
    ctx.fillPath()
    // Lit part of the slot below the knob.
    let lit = CGRect(x: x - 14, y: 230, width: 28, height: knobs[i] - 230)
    ctx.addPath(CGPath(roundedRect: lit, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(colors[i].withAlphaComponent(0.55).cgColor)
    ctx.fillPath()

    let knob = CGRect(x: x - 62, y: knobs[i] - 34, width: 124, height: 68)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: NSColor.black.withAlphaComponent(0.5).cgColor)
    ctx.addPath(CGPath(roundedRect: knob, cornerWidth: 22, cornerHeight: 22, transform: nil))
    ctx.setFillColor(colors[i].cgColor)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(CGPath(roundedRect: CGRect(x: x - 40, y: knobs[i] - 4, width: 80, height: 8), cornerWidth: 4, cornerHeight: 4, transform: nil))
    ctx.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.fillPath()
}

// Subtle top highlight and edge.
let shine = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor.white.withAlphaComponent(0.14).cgColor, NSColor.white.withAlphaComponent(0).cgColor,
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(shine, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 640), options: [])
ctx.restoreGState()
ctx.addPath(shape)
ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
ctx.setLineWidth(3)
ctx.strokePath()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
