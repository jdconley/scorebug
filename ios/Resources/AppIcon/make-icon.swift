// Draws the Scorebug app icon (1024×1024 PNG) with CoreGraphics and the bundled
// Barlow Condensed font: a scorebug card over a hardwood volleyball court.
// Regenerate after changing the design:
//   swift ios/Resources/AppIcon/make-icon.swift
import AppKit
import CoreText
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let font = root.appendingPathComponent("Fonts/BarlowCondensed-Bold.ttf")
CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}

func gradient(_ ctx: CGContext, _ top: UInt32, _ bottom: UInt32, top y0: CGFloat, bottom y1: CGFloat) {
    let g = CGGradient(colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func roundedRect(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, fill: CGColor) {
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.setFillColor(fill); ctx.fillPath()
}

func draw(size: Int, to url: URL) throws {
    let s = CGFloat(size)
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    // Hardwood court, lit from above, with sidelines in perspective, the attack line and the net.
    gradient(ctx, 0xFFAE51, 0xAD471E, top: 1024, bottom: 0)
    ctx.setStrokeColor(color(0xFFF6EA, 0.9)); ctx.setLineWidth(20)
    ctx.move(to: CGPoint(x: 210, y: 1024)); ctx.addLine(to: CGPoint(x: -80, y: 380)); ctx.strokePath()
    ctx.move(to: CGPoint(x: 814, y: 1024)); ctx.addLine(to: CGPoint(x: 1104, y: 380)); ctx.strokePath()
    ctx.move(to: CGPoint(x: 0, y: 760)); ctx.addLine(to: CGPoint(x: 1024, y: 760)); ctx.strokePath()
    ctx.setFillColor(color(0x0B0D10, 0.85)); ctx.fill(CGRect(x: 0, y: 860, width: 1024, height: 22))
    ctx.setFillColor(color(0xF2F4F7)); ctx.fill(CGRect(x: 0, y: 882, width: 1024, height: 10))

    // The scorebug: two team rows on a dark card with a soft drop shadow.
    let card = CGRect(x: 112, y: 200, width: 800, height: 490)
    let k = card.height / 420
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18 * k), blur: 48 * k, color: color(0x000000, 0.55))
    roundedRect(ctx, card, radius: 64 * k, fill: color(0x1B1F25))
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: card, cornerWidth: 64 * k, cornerHeight: 64 * k, transform: nil)); ctx.clip()
    gradient(ctx, 0x262A30, 0x0B0D10, top: card.maxY, bottom: card.midY)
    ctx.restoreGState()

    func row(y: CGFloat, team: UInt32, score: String, dim: Bool) {
        roundedRect(ctx, CGRect(x: card.minX + 56 * k, y: y, width: 52 * k, height: 140 * k), radius: 15 * k,
                    fill: color(team))
        // Name stand-in: a rounded bar, so the icon reads at any size and in any language.
        roundedRect(ctx, CGRect(x: card.minX + 136 * k, y: y + 46 * k, width: 205 * k, height: 48 * k),
                    radius: 24 * k, fill: color(0xF2F4F7, dim ? 0.58 : 0.96))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont(name: "BarlowCondensed-Bold", size: 200 * k)!,
            .foregroundColor: NSColor(cgColor: color(0xF2F4F7, dim ? 0.78 : 1))!,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: score, attributes: attributes))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textPosition = CGPoint(x: card.maxX - 56 * k - width, y: y + 4 * k)
        CTLineDraw(line, ctx)
    }
    row(y: card.minY + 230 * k, team: 0x2563EB, score: "25", dim: false)
    row(y: card.minY + 48 * k, team: 0xF97316, score: "23", dim: true)

    // A dark keyline keeps the live indicator distinct from the court at small sizes.
    let d = 112 * k
    let light = CGRect(x: card.maxX - d / 2 - 32 * k, y: card.maxY - d / 2, width: d, height: d)
    ctx.setFillColor(color(0x0B0D10))
    ctx.fillEllipse(in: light.insetBy(dx: -14, dy: -14))
    ctx.setFillColor(color(0xE5372C))
    ctx.fillEllipse(in: light)

    guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    let rep = NSBitmapImageRep(cgImage: image)
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

let web = root.appendingPathComponent("../../apps/control-plane/public").standardizedFileURL
let outputs: [(URL, Int)] = [
    (root.appendingPathComponent("Assets.xcassets/AppIcon.appiconset/AppIcon.png"), 1024),
    (root.appendingPathComponent("WatchAssets.xcassets/AppIcon.appiconset/AppIcon.png"), 1024),
    (root.appendingPathComponent("Assets.xcassets/BrandIcon.imageset/BrandIcon.png"), 288),
    (web.appendingPathComponent("icon-512.png"), 512),
    (web.appendingPathComponent("icon-192.png"), 192),
    (web.appendingPathComponent("apple-touch-icon.png"), 180),
    (web.appendingPathComponent("favicon-32.png"), 32),
]
for (output, size) in outputs {
    try draw(size: size, to: output)
    print("wrote \(output.path)")
}

// Package all browser sizes in one Windows icon file.
let ico = Process()
ico.executableURL = URL(fileURLWithPath: "/usr/bin/env")
ico.arguments = ["magick", web.appendingPathComponent("icon-512.png").path, "-define",
                 "icon:auto-resize=48,32,16", web.appendingPathComponent("favicon.ico").path]
try ico.run()
ico.waitUntilExit()
guard ico.terminationStatus == 0 else { fatalError("Install ImageMagick to rebuild favicon.ico") }
