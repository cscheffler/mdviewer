// Generates a placeholder AppIcon.iconset from a letter + gradient.
// Usage: swift Scripts/make-icon.swift <letter> <output.iconset dir>
// Replace with a real icon whenever you have one — just drop a 1024x1024
// PNG set into the .iconset directory, or hand-author App/AppIcon.icns.
import AppKit

let letter = CommandLine.arguments.count > 1 ? String(CommandLine.arguments[1].prefix(2)) : "A"
let outDir = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "AppIcon.iconset"

let sizes: [(pt: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1),
    (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func render(px: Int) -> Data {
    let image = NSImage(size: NSSize(width: px, height: px))
    image.lockFocus()
    let side = CGFloat(px)
    let rect = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.06, dy: side * 0.06)
    let path = NSBezierPath(roundedRect: rect, xRadius: side * 0.22, yRadius: side * 0.22)
    NSGradient(
        starting: NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.95, alpha: 1),
        ending: NSColor(calibratedRed: 0.55, green: 0.30, blue: 0.85, alpha: 1)
    )!.draw(in: path, angle: -90)

    let text = letter.uppercased() as NSString
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: side * (letter.count > 1 ? 0.34 : 0.5), weight: .semibold),
        .foregroundColor: NSColor.white,
    ]
    let textSize = text.size(withAttributes: attributes)
    text.draw(
        at: NSPoint(x: (side - textSize.width) / 2, y: (side - textSize.height) / 2),
        withAttributes: attributes
    )
    image.unlockFocus()

    let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: px, height: px)
    return rep.representation(using: .png, properties: [:])!
}

for (pt, scale) in sizes {
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try render(px: pt * scale).write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
print("Generated \(sizes.count) icon sizes in \(outDir)")
