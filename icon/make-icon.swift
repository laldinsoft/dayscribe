// Draws DayScribe's app icon at 1024 × 1024: a day-to-a-page calendar sheet on the macOS icon grid, with notes
// already written and a last line that is still a sound wave settling into text.
// Usage: swift icon/make-icon.swift out.png
import AppKit
let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let cg = NSGraphicsContext.current!.cgContext
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func linear(_ colors: [NSColor], _ locations: [CGFloat], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: locations)!
    cg.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
rgb(0x10224a).setFill(); shape.fill()
cg.restoreGState()
cg.saveGState(); shape.addClip()
// Morning sky: dawn blue to deep ink.
linear([rgb(0x3a6fd0), rgb(0x1a3a80), rgb(0x0d1a3c)], [0, 0.5, 1], from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.minY))

// The page.
let page = CGRect(x: 236, y: 178, width: 552, height: 668)
let pagePath = NSBezierPath(roundedRect: page, xRadius: 44, yRadius: 44)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -16), blur: 36, color: NSColor.black.withAlphaComponent(0.45).cgColor)
rgb(0xfbf6ea).setFill(); pagePath.fill()
cg.restoreGState()
cg.saveGState(); pagePath.addClip()
linear([rgb(0xfffdf6), rgb(0xf2ead6)], [0, 1], from: CGPoint(x: 0, y: page.maxY), to: CGPoint(x: 0, y: page.minY))
// Date header band, like a day-to-a-page calendar.
let header = CGRect(x: page.minX, y: page.maxY - 150, width: page.width, height: 150)
cg.saveGState(); cg.clip(to: header)
linear([rgb(0xff8a4c), rgb(0xf0563a)], [0, 1], from: CGPoint(x: 0, y: header.maxY), to: CGPoint(x: 0, y: header.minY))
cg.restoreGState()
NSColor.black.withAlphaComponent(0.12).setFill(); NSBezierPath(rect: CGRect(x: page.minX, y: header.minY - 4, width: page.width, height: 4)).fill()
cg.restoreGState()
// Binding rings over the header.
for x in [page.minX + 150, page.maxX - 150] {
    let hole = NSBezierPath(ovalIn: CGRect(x: x - 20, y: page.maxY - 52, width: 40, height: 40))
    rgb(0x9c2d1c, 0.55).setFill(); hole.fill()
    let ring = NSBezierPath(roundedRect: CGRect(x: x - 11, y: page.maxY - 36, width: 22, height: 80), xRadius: 11, yRadius: 11)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -3), blur: 6, color: NSColor.black.withAlphaComponent(0.4).cgColor)
    rgb(0xc9ced8).setFill(); ring.fill()
    cg.restoreGState()
    cg.saveGState(); ring.addClip()
    linear([rgb(0x8a91a0), rgb(0xf4f6fa), rgb(0x9aa1b0)], [0, 0.45, 1], from: CGPoint(x: x - 11, y: 0), to: CGPoint(x: x + 11, y: 0))
    cg.restoreGState()
}

// Written lines.
let left = page.minX + 64, right = page.maxX - 64
let ink = rgb(0x8c96ab)
let rows: [(CGFloat, CGFloat)] = [(608, 1.0), (538, 0.82), (468, 0.93)]
for (y, frac) in rows {
    let r = NSBezierPath(roundedRect: CGRect(x: left, y: y - 11, width: (right - left) * frac, height: 22), xRadius: 11, yRadius: 11)
    ink.setFill(); r.fill()
}
// The line being spoken: a waveform that settles into a written line.
let waveY: CGFloat = 330
let heights: [CGFloat] = [70, 140, 200, 120, 210, 130, 70, 36]
let barW: CGFloat = 22, gap: CGFloat = 13
var x = left
for (i, h) in heights.enumerated() {
    let t = CGFloat(i) / CGFloat(heights.count - 1)
    let c = rgb(0xff7a3d).blended(withFraction: t * 0.55, of: ink)!
    let bar = NSBezierPath(roundedRect: CGRect(x: x, y: waveY - h / 2, width: barW, height: h), xRadius: barW / 2, yRadius: barW / 2)
    c.setFill(); bar.fill()
    x += barW + gap
}
let tail = NSBezierPath(roundedRect: CGRect(x: x, y: waveY - 11, width: right - x - 40, height: 22), xRadius: 11, yRadius: 11)
ink.setFill(); tail.fill()
// Caret at the end of the line.
let caret = NSBezierPath(roundedRect: CGRect(x: right - 18, y: waveY - 34, width: 10, height: 68), xRadius: 5, yRadius: 5)
rgb(0xf0563a).setFill(); caret.fill()

linear([NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)], [0, 1],
       from: CGPoint(x: 0, y: body.maxY), to: CGPoint(x: 0, y: body.maxY - 260))
cg.restoreGState()
shape.lineWidth = 2
NSColor.white.withAlphaComponent(0.08).setStroke(); shape.stroke()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
