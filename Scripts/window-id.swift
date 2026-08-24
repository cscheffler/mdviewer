// Prints the CoreGraphics window number of the frontmost normal window
// owned by the given PID. Used by screenshot.sh.
// Usage: swift Scripts/window-id.swift <pid>
import CoreGraphics
import Foundation

guard CommandLine.arguments.count > 1, let pid = Int32(CommandLine.arguments[1]) else {
    FileHandle.standardError.write(Data("usage: window-id.swift <pid>\n".utf8))
    exit(2)
}

let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []

for window in windows {
    guard let owner = window[kCGWindowOwnerPID as String] as? Int32, owner == pid,
          let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
          let number = window[kCGWindowNumber as String] as? Int
    else { continue }

    // Skip zero-size windows (offscreen panels, etc.)
    if let bounds = window[kCGWindowBounds as String] as? [String: Any],
       let height = bounds["Height"] as? Double, height < 40 { continue }

    print(number)
    exit(0)
}
exit(1)
