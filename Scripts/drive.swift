// Drives the running app by hand — real scroll and click events, delivered to a
// named pane, plus a read-back of where each pane sits.
//
// Synthetic input failed in four consecutive milestones and every hands-on
// check went down as "inconclusive". Two things fix that, and both are load
// bearing:
//
//   1. **Activate the app first.** An event posted to a background app is
//      delivered to whatever is frontmost instead.
//   2. **Give the event a location inside the target pane.** A CGEvent with no
//      `location` goes wherever the real cursor happens to be — which, when the
//      run was started from a terminal, is the terminal.
//
// Pane geometry comes from the accessibility tree: the source pane is the
// AXTextArea, the preview is the AXWebArea, and each one's AXPosition/AXSize is
// already in the flipped global coordinates CGEvent wants.
//
// Requires **Accessibility** permission for whichever terminal runs it, once:
//   System Settings > Privacy & Security > Accessibility
// Both halves need it — reading the AX tree and posting events.
//
// Usage (APP_NAME defaults to MDViewer):
//   swift Scripts/drive.swift panes                 list the panes and frames
//   swift Scripts/drive.swift read                  where each pane sits
//   swift Scripts/drive.swift scroll <pane> <n>     n notches, + is downwards
//   swift Scripts/drive.swift click <pane> [dx dy]  click, default pane centre
//   swift Scripts/drive.swift key <cmd+2>           a keystroke, e.g. tab select
//
// <pane> is `source` or `preview`. `dx`/`dy` are fractions of the pane
// (0…1) from its top-left; they default to the middle.
import AppKit
import ApplicationServices

let appName = ProcessInfo.processInfo.environment["APP_NAME"] ?? "MDViewer"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

// MARK: - The app

guard AXIsProcessTrusted() else {
    fail("""
    error: this terminal has no Accessibility permission, so it can neither read
    the app's panes nor post events to them. Grant it once:

      System Settings > Privacy & Security > Accessibility
        -> enable your terminal (Terminal, iTerm, Ghostty, VS Code, ...)

    Then fully quit and reopen the terminal. Open the pane directly with:

      open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    """)
}

let running = NSWorkspace.shared.runningApplications.first {
    $0.localizedName == appName || $0.bundleURL?.deletingPathExtension().lastPathComponent == appName
}
guard let running else { fail("error: \(appName) is not running — `make run` first") }

// MARK: - The accessibility tree

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
    else { return nil }
    return value
}

func children(of element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] ?? []
}

func role(of element: AXUIElement) -> String {
    attribute(element, kAXRoleAttribute as String) as? String ?? ""
}

func frame(of element: AXUIElement) -> CGRect? {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let position = attribute(element, kAXPositionAttribute as String),
          let extent = attribute(element, kAXSizeAttribute as String),
          AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(extent as! AXValue, .cgSize, &size)
    else { return nil }
    return CGRect(origin: origin, size: size)
}

/// Every element of the given role, in tree order. The panes are several levels
/// down inside SwiftUI's hosting views, so this walks rather than indexes.
func descendants(of root: AXUIElement, role wanted: String, depth: Int = 0) -> [AXUIElement] {
    guard depth < 40 else { return [] }
    var found: [AXUIElement] = []
    for child in children(of: root) {
        if role(of: child) == wanted { found.append(child) }
        found += descendants(of: child, role: wanted, depth: depth + 1)
    }
    return found
}

let app = AXUIElementCreateApplication(running.processIdentifier)

/// Key events go to the *frontmost* app, whatever their location says, so
/// without this ⌘2 lands in the terminal. `NSRunningApplication.activate()` is
/// not enough on its own — a command-line tool is not itself an app and macOS
/// declines to let it hand focus over — so the accessibility route does the
/// work, which is available anyway since posting events needs the same
/// permission. (Scroll and click carry a location and reach the window under
/// it either way; this is what makes the keyboard usable.)
func activate() {
    guard !running.isActive else { return }
    running.activate()
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if let windows = attribute(app, kAXWindowsAttribute as String) as? [AXUIElement],
       let main = windows.first {
        AXUIElementPerformAction(main, kAXRaiseAction as CFString)
    }
    for _ in 0..<20 {
        if running.isActive { return }
        usleep(50_000)
    }
    FileHandle.standardError.write(Data("warning: \(appName) did not come forward\n".utf8))
}

activate()

func ancestor(of element: AXUIElement, role wanted: String) -> AXUIElement? {
    var node: AXUIElement? = element
    for _ in 0..<8 {
        guard let current = node else { return nil }
        if role(of: current) == wanted { return current }
        node = attribute(current, kAXParentAttribute as String).map { $0 as! AXUIElement }
    }
    return nil
}

/// The pane elements, by name. The source pane is the text view; the preview is
/// the web view's content area.
///
/// `viewport` is the enclosing scroll area's frame, not the element's own: both
/// panes report the size of the whole *document* — 5917 pt of source in a 700 pt
/// window — and an event aimed at the middle of that lands off screen.
func pane(_ name: String) -> (element: AXUIElement, viewport: CGRect)? {
    let wanted = name == "source" ? "AXTextArea" : "AXWebArea"
    for element in descendants(of: app, role: wanted) {
        guard let box = frame(of: element), box.width > 40, box.height > 40 else { continue }
        let clip = ancestor(of: element, role: "AXScrollArea").flatMap(frame(of:))
        return (element, clip ?? box)
    }
    return nil
}

/// Where the pane sits, as a fraction of its scrollable extent. The scroll area
/// wrapping the pane owns the scroller, and its value is already 0…1.
func scrollFraction(_ element: AXUIElement) -> Double? {
    var node: AXUIElement? = element
    for _ in 0..<8 {
        guard let current = node else { break }
        if role(of: current) == "AXScrollArea",
           let bar = attribute(current, kAXVerticalScrollBarAttribute as String) {
            let scroller = bar as! AXUIElement
            if let value = attribute(scroller, kAXValueAttribute as String) as? Double {
                return value
            }
        }
        node = attribute(current, kAXParentAttribute as String).map { $0 as! AXUIElement }
    }
    return nil
}

/// The source pane can say more than a fraction: the characters actually on
/// screen, which is what a sync check wants to compare against the preview.
func visibleRange(_ element: AXUIElement) -> CFRange? {
    guard let value = attribute(element, kAXVisibleCharacterRangeAttribute as String)
    else { return nil }
    var range = CFRange()
    guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
    return range
}

/// The text the *preview* has at the top of its viewport — the counterpart of
/// the source pane's top line, and the only thing that actually says whether
/// the two panes agree.
///
/// Accumulated rather than taken from the first leaf: highlight.js wraps every
/// keyword in its own span, so inside a code block the first accessible string
/// is "let".
func previewTopText(_ element: AXUIElement, viewport: CGRect,
                    into found: inout String, depth: Int = 0) {
    guard depth < 30, found.count < 60 else { return }
    for child in children(of: element) {
        if found.count >= 60 { return }
        if let box = frame(of: child), box.maxY <= viewport.minY + 1 { continue }
        if let text = attribute(child, kAXValueAttribute as String) as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            found += text
            continue
        }
        previewTopText(child, viewport: viewport, into: &found, depth: depth + 1)
    }
}

func describe(_ name: String) -> String {
    guard let (element, viewport) = pane(name) else { return "\(name): not found" }
    var parts = ["\(name):"]
    if let fraction = scrollFraction(element) {
        parts.append(String(format: "scroll %.4f", fraction))
    }
    if name == "source" {
        if let range = visibleRange(element) { parts.append("chars from \(range.location)") }
        if let text = attribute(element, kAXValueAttribute as String) as? String,
           let range = visibleRange(element) {
            let characters = Array(text)
            if range.location >= 0, range.location < characters.count {
                let end = min(range.location + 80, characters.count)
                let head = String(characters[range.location..<end])
                    .split(separator: "\n").first.map(String.init) ?? ""
                parts.append("top \(head.prefix(60).debugDescription)")
            }
        }
    } else {
        var text = ""
        previewTopText(element, viewport: viewport, into: &text)
        if !text.isEmpty { parts.append("top \(text.prefix(60).debugDescription)") }
    }
    return parts.joined(separator: "  ")
}

func geometry(_ name: String) -> String {
    guard let (_, viewport) = pane(name) else { return "\(name): not found" }
    return "\(name): viewport \(Int(viewport.minX)),\(Int(viewport.minY)) "
        + "\(Int(viewport.width))x\(Int(viewport.height))"
}

// MARK: - Events

func point(in box: CGRect, dx: Double, dy: Double) -> CGPoint {
    CGPoint(x: box.minX + box.width * dx, y: box.minY + box.height * dy)
}

func scroll(_ name: String, notches: Int, dx: Double = 0.5, dy: Double = 0.5) {
    guard let (_, box) = pane(name) else { fail("error: no \(name) pane") }
    let where_ = point(in: box, dx: dx, dy: dy)
    // One notch at a time, as a trackpad would: a single large event is
    // sometimes coalesced into a smaller scroll than it asked for.
    let step = notches < 0 ? 1 : -1
    for _ in 0..<abs(notches) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                  wheelCount: 1, wheel1: Int32(step),
                                  wheel2: 0, wheel3: 0)
        else { fail("error: could not build a scroll event") }
        // Without this the event goes wherever the real cursor is.
        event.location = where_
        event.post(tap: .cghidEventTap)
        usleep(12_000)
    }
    usleep(150_000)     // let the follower's settle passes finish (§7.1)
}

func click(_ name: String, dx: Double, dy: Double) {
    guard let (_, box) = pane(name) else { fail("error: no \(name) pane") }
    let where_ = point(in: box, dx: dx, dy: dy)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: where_, mouseButton: .left)
        else { fail("error: could not build a click event") }
        event.post(tap: .cghidEventTap)
        usleep(30_000)
    }
    usleep(100_000)
}

/// A keystroke to the app, for the things that are not scrolls: ⌘1 and ⌘2
/// select tabs (§9.3), and Page Down scrolls a pane the way a reader does
/// without touching the trackpad.
let keyCodes: [String: CGKeyCode] = [
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23,
    "6": 22, "7": 26, "8": 28, "9": 25,
    "up": 126, "down": 125, "left": 123, "right": 124,
    "pageup": 116, "pagedown": 121, "home": 115, "end": 119,
    "tab": 48, "space": 49, "escape": 53, "return": 36,
    "[": 33, "]": 30, ",": 43, ".": 47, "/": 44,
]

func press(_ spec: String) {
    var parts = spec.lowercased().split(separator: "+").map(String.init)
    guard let name = parts.popLast(), let code = keyCodes[name] else {
        fail("error: unknown key \(spec) — known: \(keyCodes.keys.sorted().joined(separator: " "))")
    }
    var flags: CGEventFlags = []
    for modifier in parts {
        switch modifier {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "opt", "alt", "option": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: fail("error: unknown modifier \(modifier)")
        }
    }
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        else { fail("error: could not build a key event") }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        usleep(20_000)
    }
    usleep(250_000)
}

// MARK: - Commands

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    fail("""
    usage: drive.swift panes | read
           drive.swift scroll <source|preview> <notches>
           drive.swift click  <source|preview> [dx dy]
           drive.swift key    <cmd+2 | pagedown | …>
    """)
}

switch command {
case "panes":
    print(geometry("source"))
    print(geometry("preview"))

case "read":
    print(describe("source"))
    print(describe("preview"))

case "scroll":
    guard arguments.count >= 3, let notches = Int(arguments[2]) else {
        fail("usage: drive.swift scroll <source|preview> <notches>")
    }
    scroll(arguments[1], notches: notches)
    print(describe("source"))
    print(describe("preview"))

case "key":
    guard arguments.count >= 2 else { fail("usage: drive.swift key <cmd+2 | pagedown | …>") }
    press(arguments[1])
    print(describe("source"))
    print(describe("preview"))

case "click":
    guard arguments.count >= 2 else { fail("usage: drive.swift click <source|preview> [dx dy]") }
    let dx = arguments.count > 2 ? Double(arguments[2]) ?? 0.5 : 0.5
    let dy = arguments.count > 3 ? Double(arguments[3]) ?? 0.5 : 0.5
    click(arguments[1], dx: dx, dy: dy)

default:
    fail("unknown command \(command)")
}
