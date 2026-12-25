// Draws the app icon set: swift icon.swift <out.iconset>
import AppKit
let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (n, px) in [("16x16",16),("16x16@2x",32),("32x32",32),("32x32@2x",64),("128x128",128),("128x128@2x",256),("256x256",256),("256x256@2x",512),("512x512",512),("512x512@2x",1024)] {
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    let s = CGFloat(px) / 1024
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ rad: CGFloat, _ c: NSColor) {
        c.setFill(); NSBezierPath(roundedRect: .init(x: x*s, y: y*s, width: w*s, height: h*s), xRadius: rad*s, yRadius: rad*s).fill()
    }
    let ink = NSColor(red: 0.07, green: 0.24, blue: 0.27, alpha: 1), sun = NSColor(red: 1, green: 0.78, blue: 0.29, alpha: 1)
    box(100, 100, 824, 824, 185, ink)
    box(230, 380, 440, 300, 36, .white); box(190, 330, 520, 40, 20, .white)
    box(600, 290, 220, 400, 48, ink); box(622, 312, 176, 356, 34, sun)
    try! r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/icon_\(n).png"))
}
