// Run from the repository root: swift scripts/artwork/GenerateAppIcon.swift
// Original vector artwork, inspired by the app's keyboard status symbol.
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assets = root.appendingPathComponent("DeusKVM/Assets.xcassets/AppIcon.appiconset")

func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

func render(_ size: Int, units: CGFloat, draw: () -> Void) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let scale = CGFloat(size) / units
    context.cgContext.scaleBy(x: scale, y: scale)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

func drawAppIcon() {
    let tile = rounded(NSRect(x: 64, y: 64, width: 896, height: 896), 204)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    NSColor(calibratedRed: 0.23, green: 0.24, blue: 0.73, alpha: 1).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [
        NSColor(calibratedRed: 0.30, green: 0.22, blue: 0.78, alpha: 1),
        NSColor(calibratedRed: 0.19, green: 0.46, blue: 0.96, alpha: 1)
    ])!.draw(in: tile, angle: 90)
    NSColor.white.withAlphaComponent(0.22).setStroke()
    tile.lineWidth = 3
    tile.stroke()

    // A broad, centered keyboard with a clear space bar and two rows of keys.
    let keyboard = rounded(NSRect(x: 198, y: 318, width: 628, height: 388), 62)
    NSGraphicsContext.saveGraphicsState()
    let glyphShadow = NSShadow()
    glyphShadow.shadowColor = NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.40, alpha: 0.28)
    glyphShadow.shadowBlurRadius = 14
    glyphShadow.shadowOffset = NSSize(width: 0, height: -10)
    glyphShadow.set()
    NSColor.white.setStroke()
    keyboard.lineWidth = 30
    keyboard.stroke()
    NSGraphicsContext.restoreGraphicsState()

    NSColor.white.setFill()
    for y in [CGFloat(574), 486] {
        for column in 0 ..< 6 {
            rounded(NSRect(x: 262 + CGFloat(column) * 86, y: y, width: 70, height: 54), 12).fill()
        }
    }
    rounded(NSRect(x: 262, y: 398, width: 70, height: 54), 12).fill()
    rounded(NSRect(x: 348, y: 398, width: 328, height: 54), 12).fill()
    rounded(NSRect(x: 692, y: 398, width: 70, height: 54), 12).fill()
}

/// Use the full tray width and leave enough space between keys at 16 px.
func drawTrayIcon(size: Int) {
    NSColor.white.setStroke()
    NSColor.white.setFill()
    let keyboard = rounded(NSRect(x: 0.5, y: 3.5, width: 15, height: 9), 1.5)
    keyboard.lineWidth = 1
    keyboard.stroke()

    // Snap the smallest keys to single pixels so adjacent keys stay distinct.
    let key: CGFloat = size == 16 ? 1 : 1.25
    func drawKey(_ x: CGFloat, _ y: CGFloat, width: CGFloat) {
        let rect = NSRect(x: x, y: y, width: width, height: key)
        rounded(size == 16 ? NSIntegralRectWithOptions(rect, .alignAllEdgesNearest) : rect, 0.25).fill()
    }
    for y in [11 - key, 8 - key / 2] {
        for column in 0 ..< 6 {
            drawKey(2 + CGFloat(column) * (12 - key) / 5, y, width: key)
        }
    }
    drawKey(2, 5, width: key)
    drawKey(4, 5, width: 8)
    drawKey(14 - key, 5, width: key)
}

let sizes = [16, 32, 48, 64, 128, 256, 512, 1024]
let images = Dictionary(uniqueKeysWithValues: sizes.map { ($0, render($0, units: 1024, draw: drawAppIcon)) })
let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: assets.appendingPathComponent("Contents.json")))
    as! [String: Any]
for image in manifest["images"] as! [[String: String]] {
    let size = Int(image["size"]!.components(separatedBy: "x")[0])!
    let scale = image["scale"] == "2x" ? 2 : 1
    try images[size * scale]!.write(to: assets.appendingPathComponent(image["filename"]!))
}

/// Package native PNG resolutions for Windows DPI scaling.
func writeIcon(_ name: String, sizes: [Int], image: (Int) -> Data) throws {
    var ico = Data()
    func appendWord(_ value: some FixedWidthInteger) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { ico.append(contentsOf: $0) }
    }

    let frames = sizes.map(image)
    appendWord(UInt16(0)); appendWord(UInt16(1)); appendWord(UInt16(sizes.count))
    var offset = 6 + 16 * sizes.count
    for (size, data) in zip(sizes, frames) {
        let dimension = UInt8(size == 256 ? 0 : size)
        ico.append(contentsOf: [dimension, dimension, 0, 0])
        appendWord(UInt16(1)); appendWord(UInt16(32))
        appendWord(UInt32(data.count)); appendWord(UInt32(offset))
        offset += data.count
    }

    for frame in frames {
        ico.append(frame)
    }
    try ico.write(to: root.appendingPathComponent("windows/DeusKVM.Companion/\(name)"))
}

try writeIcon("AppIcon.ico", sizes: sizes.filter { $0 <= 256 }) { images[$0]! }
try writeIcon("TrayIcon.ico", sizes: [16, 20, 24, 28, 32, 36, 40, 48, 64]) { size in
    render(size, units: 16) { drawTrayIcon(size: size) }
}

print("Generated Mac app icons and Windows AppIcon.ico and TrayIcon.ico")
