// Build Resources/AppIcon.icns from the MediaStack logo (a black glyph on a transparent background):
// the glyph is centered on a white macOS-style rounded square so it stays visible on dark backgrounds.
// With a second (outline) logo, also writes the menu bar template images Resources/MenuBarIcon{,@2x}.png.
// Usage: swift scripts/make-icon.swift LOGO.png [MENUBAR_LOGO.png]
import AppKit

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func loadGlyph(_ path: String) -> CGImage {
    guard let image = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fail("cannot read \(path)")
    }
    return image
}

/// RGBA pixels, rows top-down.
func pixels(_ image: CGImage) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return data
}

/// The glyph cropped to its opaque pixels; the background must be transparent.
func croppedGlyph(_ path: String) -> CGImage {
    let image = loadGlyph(path)
    let data = pixels(image)
    let width = image.width, height = image.height
    guard data[3] == 0 else { fail("\(path): expected a transparent background") }
    var minX = width, minY = height, maxX = -1, maxY = -1
    for y in 0..<height { for x in 0..<width where data[(y * width + x) * 4 + 3] > 0 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    } }
    // `cropping(to:)` uses top-down rows, like the pixel buffer.
    return image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))!
}

func png(width: Int, height: Int, draw: (CGContext) -> Void) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    draw(context)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

/// Apple's icon grid at 1024: 824-point rounded square (radius ≈ 185) with a soft shadow; glyph ~62% of the tile.
func appIcon(_ glyph: CGImage, size: Int) -> Data {
    png(width: size, height: size) { context in
        context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
        let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                          cornerWidth: 185, cornerHeight: 185, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: CGColor(gray: 0, alpha: 0.30))
        context.addPath(tile)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.restoreGState()
        let width: CGFloat = 824 * 0.62
        let height = width * CGFloat(glyph.height) / CGFloat(glyph.width)
        context.draw(glyph, in: CGRect(x: 512 - width / 2, y: 512 - height / 2, width: width, height: height))
    }
}

/// Menu bar template image: glyph 16 pt tall, black on transparent (macOS tints it).
func menuBarIcon(_ glyph: CGImage, scale: Int) -> Data {
    let height = 16 * scale
    let width = Int((CGFloat(height) * CGFloat(glyph.width) / CGFloat(glyph.height)).rounded(.up))
    return png(width: width, height: height) { context in
        context.draw(glyph, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
}

let arguments = CommandLine.arguments
guard (2...3).contains(arguments.count) else { fail("usage: swift scripts/make-icon.swift LOGO.png [MENUBAR_LOGO.png]", code: 64) }
let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Resources")

let glyph = croppedGlyph(arguments[1])
let iconset = FileManager.default.temporaryDirectory.appending(path: "AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    try appIcon(glyph, size: points).write(to: iconset.appending(path: "icon_\(points)x\(points).png"))
    try appIcon(glyph, size: points * 2).write(to: iconset.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let icns = resources.appending(path: "AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fail("iconutil failed") }
print(icns.path)

if arguments.count == 3 {
    let outline = croppedGlyph(arguments[2])
    for (scale, name) in [(1, "MenuBarIcon.png"), (2, "MenuBarIcon@2x.png")] {
        let url = resources.appending(path: name)
        try menuBarIcon(outline, scale: scale).write(to: url)
        print(url.path)
    }
}
