import AppKit
import Foundation

guard CommandLine.arguments.count > 1 else { exit(1) }
let outPath = CommandLine.arguments[1]
let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("RayoFlow.iconset")
try? FileManager.default.removeItem(at: tmpDir)
try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let pad = CGFloat(size) * 0.08
    let box = rect.insetBy(dx: pad, dy: pad)
    let radius = box.width * 0.225

    // Obsidian squircle background
    let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
    NSColor(calibratedRed: 0.055, green: 0.058, blue: 0.072, alpha: 1.0).setFill()
    path.fill()

    // Subtle hairline border
    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    path.lineWidth = max(1.0, CGFloat(size) * 0.015)
    path.stroke()

    // 5 crisp waveform bars with electric amber center peak ("Rayo")
    let heights: [CGFloat] = [0.22, 0.40, 0.56, 0.36, 0.20]
    let barW = box.width * 0.078
    let gap = box.width * 0.064
    let totalW = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    let startX = box.midX - totalW / 2.0

    for (i, hFrac) in heights.enumerated() {
        let h = box.height * hFrac
        let x = startX + CGFloat(i) * (barW + gap)
        let y = box.midY - h / 2.0
        if i == 2 {
            NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.22, alpha: 1.0).setFill()
        } else {
            NSColor(calibratedWhite: 0.96, alpha: 1.0).setFill()
        }
        let bar = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barW, height: h), xRadius: barW / 2, yRadius: barW / 2)
        bar.fill()
    }

    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

for (name, sz) in specs {
    try renderIcon(size: sz).write(to: tmpDir.appendingPathComponent(name))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpDir.path, "-o", outPath]
try proc.run()
proc.waitUntilExit()
try? FileManager.default.removeItem(at: tmpDir)
exit(proc.terminationStatus)
