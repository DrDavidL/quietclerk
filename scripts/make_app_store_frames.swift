// Builds 2880×1800 Mac App Store screenshots: a caption over a blue backdrop with the app
// capture centred below and, optionally, a second capture (such as the menu-bar menu) inset at the
// top right. Usage:
//   swift scripts/make_app_store_frames.swift <spec.json> <output-folder>
// spec.json: [{"file": "1-menu-bar.png", "caption": "…", "subcaption": "…", "image": "/path.png",
//              "inset": "/optional/path.png"}]
// Captures should be made on a synthetic demo folder: listings are public.
import AppKit

struct Frame: Decodable {
    let file: String
    let caption: String
    let subcaption: String?
    let image: String
    let inset: String?
}

let width = 2880.0, height = 1800.0
let args = CommandLine.arguments
guard args.count == 3, let data = FileManager.default.contents(atPath: args[1]),
      let frames = try? JSONDecoder().decode([Frame].self, from: data) else {
    FileHandle.standardError.write("usage: make_app_store_frames.swift <spec.json> <output-folder>\n".data(using: .utf8)!)
    exit(2)
}
let outDir = URL(fileURLWithPath: args[2], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func load(_ path: String) -> CGImage {
    guard let image = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        FileHandle.standardError.write("cannot read \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    return image
}

func drawText(_ text: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, centerY: CGFloat) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor.white.withAlphaComponent(alpha),
        .paragraphStyle: style,
    ]
    let string = NSAttributedString(string: text, attributes: attributes)
    let bounds = string.boundingRect(with: NSSize(width: width - 240, height: 400), options: .usesLineFragmentOrigin)
    string.draw(with: NSRect(x: 120, y: centerY - bounds.height / 2, width: width - 240, height: bounds.height),
                options: .usesLineFragmentOrigin)
}

func drawShadowed(_ image: CGImage, in rect: CGRect, context: CGContext) {
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -24), blur: 70, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    context.draw(image, in: rect)
    context.restoreGState()
}

for frame in frames {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(height), bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let context = NSGraphicsContext.current!.cgContext

    // Backdrop: the app icon's blue, darker at the bottom.
    let colors = [NSColor(red: 0.14, green: 0.42, blue: 0.95, alpha: 1).cgColor,
                  NSColor(red: 0.04, green: 0.20, blue: 0.62, alpha: 1).cgColor] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: 0), options: [])

    drawText(frame.caption, size: 104, weight: .bold, alpha: 1, centerY: height - 170)
    if let sub = frame.subcaption {
        drawText(sub, size: 50, weight: .regular, alpha: 0.85, centerY: height - 290)
    }

    // The capture fills the space below the caption, never upscaled past 1.4×.
    let capture = load(frame.image)
    let top = height - (frame.subcaption == nil ? 290 : 380)
    let box = CGSize(width: width - 320, height: top - 90)
    let scale = min(box.width / CGFloat(capture.width), box.height / CGFloat(capture.height), 1.4)
    let size = CGSize(width: CGFloat(capture.width) * scale, height: CGFloat(capture.height) * scale)
    let rect = CGRect(x: (width - size.width) / 2, y: 90 + (box.height - size.height) / 2, width: size.width, height: size.height)
    drawShadowed(capture, in: rect, context: context)

    if let insetPath = frame.inset {
        let inset = load(insetPath)
        let insetScale = min(1.6, (width * 0.34) / CGFloat(inset.width))
        let insetSize = CGSize(width: CGFloat(inset.width) * insetScale, height: CGFloat(inset.height) * insetScale)
        // Overlaps the capture's top-right corner and never rises into the caption.
        let insetRect = CGRect(x: min(rect.maxX - insetSize.width * 0.6, width - insetSize.width - 60),
                               y: rect.maxY - insetSize.height - 30, width: insetSize.width, height: insetSize.height)
        drawShadowed(inset, in: insetRect, context: context)
    }

    NSGraphicsContext.restoreGraphicsState()
    let url = outDir.appendingPathComponent(frame.file)
    try rep.representation(using: .png, properties: [:])!.write(to: url)
    print("wrote \(url.path) (\(Int(width))×\(Int(height)))")
}
