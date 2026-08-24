import AppKit
import SwiftUI

/// Example AppKit bridge. Real Mac apps almost always need one of these —
/// SwiftUI still has gaps (text systems, scroll behaviour, window chrome).
/// Use this as the pattern: wrap the NSView, update it in `updateNSView`.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
    }
}
