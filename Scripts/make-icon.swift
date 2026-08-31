// Draws MDViewer's app icon: the two-pane split the whole app is about —
// rendered prose on the left, monospace source on the right.
//
// Generated rather than hand-authored so it re-renders at every size from the
// same geometry; a bitmap scaled down to 16 pt loses the split entirely.
// Usage: swift Scripts/make-icon.swift <output.iconset dir>
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"

let sizes: [(pt: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1),
    (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func render(px: Int) -> Data {
    let image = NSImage(size: NSSize(width: px, height: px))
    image.lockFocus()
    let side = CGFloat(px)

    // macOS 26 icons sit in the system's rounded square with a small inset.
    let plate = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.055, dy: side * 0.055)
    let radius = side * 0.225
    NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius).setClip()
    NSGradient(
        starting: NSColor(srgbRed: 0.16, green: 0.20, blue: 0.30, alpha: 1),
        ending: NSColor(srgbRed: 0.08, green: 0.10, blue: 0.16, alpha: 1)
    )?.draw(in: plate, angle: -90)

    // The page, inset within the plate. Below about 32 px the panes are fewer
    // pixels than the gap between them, so the detail is dropped rather than
    // drawn as mush.
    let page = plate.insetBy(dx: side * 0.135, dy: side * 0.155)
    let detailed = px >= 64

    let gutter = side * 0.012
    let paneWidth = (page.width - gutter) / 2
    let left = NSRect(x: page.minX, y: page.minY, width: paneWidth, height: page.height)
    let right = NSRect(x: page.maxX - paneWidth, y: page.minY, width: paneWidth, height: page.height)

    func fill(_ rect: NSRect, _ colour: NSColor, radius: CGFloat) {
        colour.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    // Rendered on the left: a light page. Source on the right: a dark one.
    fill(left, NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1), radius: side * 0.03)
    fill(right, NSColor(srgbRed: 0.13, green: 0.15, blue: 0.21, alpha: 1), radius: side * 0.03)

    guard detailed else {
        image.unlockFocus()
        let tiff = image.tiffRepresentation!
        return NSBitmapImageRep(data: tiff)!.representation(using: .png, properties: [:])!
    }

    // Left: a heading rule and prose lines, in the ink of a rendered page.
    let margin = paneWidth * 0.14
    let lineHeight = page.height * 0.075
    var y = left.maxY - margin - lineHeight * 1.6
    fill(NSRect(x: left.minX + margin, y: y, width: paneWidth * 0.52, height: lineHeight * 1.5),
         NSColor(srgbRed: 0.13, green: 0.15, blue: 0.21, alpha: 1), radius: lineHeight * 0.25)
    y -= lineHeight * 1.9
    let prose = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.52, alpha: 1)
    for width in [0.78, 0.86, 0.62, 0.80, 0.55] as [CGFloat] {
        guard y > left.minY + margin else { break }
        fill(NSRect(x: left.minX + margin, y: y, width: (paneWidth - margin * 2) * width,
                    height: lineHeight * 0.62),
             prose, radius: lineHeight * 0.2)
        y -= lineHeight * 1.35
    }

    // Right: the same document as source — a coloured marker starting each
    // line, the way §5.1 paints it.
    y = right.maxY - margin - lineHeight * 1.6
    let markers: [(CGFloat, NSColor)] = [
        (0.18, NSColor(srgbRed: 0.53, green: 0.75, blue: 1.00, alpha: 1)),   // heading
        (0.10, NSColor(srgbRed: 0.58, green: 0.58, blue: 0.61, alpha: 1)),
        (0.10, NSColor(srgbRed: 0.58, green: 0.58, blue: 0.61, alpha: 1)),
        (0.14, NSColor(srgbRed: 0.96, green: 0.71, blue: 0.35, alpha: 1)),   // list
        (0.14, NSColor(srgbRed: 0.95, green: 0.62, blue: 0.51, alpha: 1)),   // code
    ]
    let body = NSColor(srgbRed: 0.62, green: 0.66, blue: 0.74, alpha: 1)
    for (index, marker) in markers.enumerated() {
        guard y > right.minY + margin else { break }
        let markerWidth = (paneWidth - margin * 2) * marker.0
        fill(NSRect(x: right.minX + margin, y: y, width: markerWidth, height: lineHeight * 0.62),
             marker.1, radius: lineHeight * 0.2)
        let rest = (paneWidth - margin * 2) * ([0.55, 0.70, 0.48, 0.52, 0.40] as [CGFloat])[index]
        fill(NSRect(x: right.minX + margin + markerWidth + paneWidth * 0.05, y: y,
                    width: rest, height: lineHeight * 0.62),
             body, radius: lineHeight * 0.2)
        y -= lineHeight * 1.35
    }

    image.unlockFocus()
    let tiff = image.tiffRepresentation!
    return NSBitmapImageRep(data: tiff)!.representation(using: .png, properties: [:])!
}

for size in sizes {
    let px = size.pt * size.scale
    let suffix = size.scale == 1 ? "" : "@2x"
    let name = "icon_\(size.pt)x\(size.pt)\(suffix).png"
    try! render(px: px).write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
print("wrote \(sizes.count) images to \(outDir)")
