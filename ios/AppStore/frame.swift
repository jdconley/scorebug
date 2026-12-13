// swift ios/AppStore/frame.swift <raw-dir> <out-dir> <prefix>
// Store screenshots: each raw capture named in captions.json, on the app's dark ground with its
// caption above, in a rounded frame. Output keeps the raw pixel size (portrait or landscape) and is
// a JPEG with no alpha under 1.5 MB, as App Store Connect wants. <prefix> names the files:
// iphone-1.jpg, iphone-2.jpg, …
import AppKit
import CoreText

let args = CommandLine.arguments
guard args.count == 4 else { fatalError("usage: frame.swift <raw-dir> <out-dir> <prefix>") }
let raw = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2]), prefix = args[3]
let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
CTFontManagerRegisterFontsForURL(here.appendingPathComponent("../Resources/Fonts/BarlowCondensed-Bold.ttf") as CFURL, .process, nil)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

struct Caption: Decodable { let shot: String; let title: String; let line: String }
let captions = try JSONDecoder().decode([Caption].self, from: Data(contentsOf: here.appendingPathComponent("captions.json")))

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// Scale each line using the actual font metrics, keeping long captions inside the safe area.
func centered(_ text: NSAttributedString, width: CGFloat, baseline: CGFloat, in context: CGContext) {
    let line = CTLineCreateWithAttributedString(text)
    let naturalWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let scale = min(1, width * 0.91 / naturalWidth)
    context.saveGState()
    context.translateBy(x: (width - naturalWidth * scale) / 2, y: baseline)
    context.scaleBy(x: scale, y: scale)
    context.textPosition = .zero
    CTLineDraw(line, context)
    context.restoreGState()
}

func display(_ text: String, size: CGFloat, ink: UInt32 = 0xF2F4F7) -> NSAttributedString {
    NSAttributedString(string: text.uppercased(), attributes: [
        .font: NSFont(name: "BarlowCondensed-Bold", size: size)!,
        .foregroundColor: NSColor(cgColor: color(ink))!,
        .kern: size * 0.015,
    ])
}

var index = 0
for caption in captions {
    let url = raw.appendingPathComponent("\(caption.shot).png")
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let shot = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fatalError("Missing capture: \(url.path)")
    }
    index += 1
    let w = CGFloat(shot.width), h = CGFloat(shot.height), landscape = w > h
    let short = min(w, h)
    let context = CGContext(data: nil, width: shot.width, height: shot.height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    // Opposite team colors and court lines, kept clear of the screen and captions.
    context.setFillColor(color(0x0B0D10))
    context.fill(CGRect(x: 0, y: 0, width: w, height: h))
    for (x, y, ink) in [(CGFloat.zero, h * 0.2, UInt32(0x2563EB)), (w, h * 0.85, 0xF97316)] {
        let glow = CGGradient(colorsSpace: nil, colors: [color(ink, 0.35), color(ink, 0)] as CFArray, locations: [0, 1])!
        let center = CGPoint(x: x, y: y)
        context.drawRadialGradient(glow, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: short * 0.92, options: [])
    }
    context.setStrokeColor(color(0xF2F4F7, 0.1))
    context.setLineWidth(short * 0.004)
    for x in [CGFloat.zero, w] {
        context.move(to: CGPoint(x: x, y: h * 0.42))
        context.addLine(to: CGPoint(x: x + (x == 0 ? 1 : -1) * w * 0.21, y: h))
    }
    context.move(to: CGPoint(x: 0, y: h * 0.32))
    context.addLine(to: CGPoint(x: w, y: h * 0.32))
    context.strokePath()

    let brandSize = short * (landscape ? 0.042 : 0.055)
    let brand = NSMutableAttributedString(attributedString: display("Scorebug ", size: brandSize))
    brand.append(display("Live", size: brandSize, ink: 0xE5372C))
    centered(brand, width: w, baseline: h - short * (landscape ? 0.065 : 0.1), in: context)
    let title = display(caption.title, size: short * (landscape ? 0.094 : 0.115))
    centered(title, width: w, baseline: h - short * (landscape ? 0.16 : 0.22), in: context)
    let detail = NSAttributedString(string: caption.line, attributes: [
        .font: NSFont.systemFont(ofSize: short * (landscape ? 0.042 : 0.047), weight: .medium),
        .foregroundColor: NSColor(cgColor: color(0xC9CED6))!,
    ])
    centered(detail, width: w, baseline: h - short * (landscape ? 0.22 : 0.30), in: context)

    // The screen, scaled to fit under the caption, in a rounded frame with a shadow.
    let room = CGSize(width: w * 0.9, height: h - short * (landscape ? 0.315 : 0.42))
    let scale = min(room.width / w, room.height / h)
    let size = CGSize(width: w * scale, height: h * scale)
    let rect = CGRect(x: (w - size.width) / 2, y: short * 0.05 + (room.height - size.height) / 2, width: size.width, height: size.height)
    let radius = min(size.width, size.height) * (prefix == "ipad" ? 0.025 : 0.075), border = short * 0.006
    let outer = rect.insetBy(dx: -border, dy: -border)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -short * 0.015), blur: short * 0.06, color: color(0x000000, 0.7))
    context.addPath(CGPath(roundedRect: outer, cornerWidth: radius + border, cornerHeight: radius + border, transform: nil))
    context.setFillColor(color(0x414750)); context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.clip()
    context.interpolationQuality = .high
    context.draw(shot, in: rect)
    context.restoreGState()

    // JPEG, stepping quality down until it's under 1.5 MB.
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    var quality = 0.92, data = Data()
    repeat {
        data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality])!
        quality -= 0.05
    } while data.count > 1_450_000 && quality > 0.5
    let file = out.appendingPathComponent("\(prefix)-\(index).jpg")
    try data.write(to: file)
    print("\(file.lastPathComponent) \(shot.width)x\(shot.height) \(data.count / 1024) KB  \(caption.shot)")
}
