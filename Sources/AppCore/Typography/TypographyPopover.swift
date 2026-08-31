import SwiftUI

/// §6.5's per-occurrence interaction: click a mark → a popover showing before
/// and after, with **Fix** and **Ignore**.
///
/// This is the surface that makes an Ignore reachable at all. The confirm sheet
/// (§6.4) offers one too, but the default mode is *apply automatically*, so a
/// reader on the defaults had no way to say "leave this one alone" — the
/// content-keyed ignore list §6.5 specifies had no user-facing route into it.
struct TypographyPopover: View {
    let tab: TabModel
    let substitution: Substitution
    let fix: () -> Void
    let ignore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(substitution.rule.label).font(.headline)
            comparison
            if substitution.confidence == .low {
                // §6.3 says the tool should say when it is unsure rather than
                // guess, and here there is a reader in front of it.
                Label("Ambiguous — this one is a guess.", systemImage: "questionmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Ignore", action: ignore)
                Spacer()
                Button("Fix", action: fix).keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private var comparison: some View {
        let preview = TypographySession.preview(substitution, in: tab.document.text, radius: 24)
        return VStack(alignment: .leading, spacing: 4) {
            row("Before", preview.before, .secondary)
            row("After", preview.after, .primary)
        }
    }

    private func row(_ label: String, _ text: String, _ tint: HierarchicalShapeStyle) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
            Text(text)
                .font(.callout.monospaced())
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// §6.5's toolbar: a live count of what the tool would change, which doubles as
/// the *fix all* control.
///
/// The count is the lexer's own and nothing else's — §6.5 is explicit that live
/// marks are lower fidelity than the command's, so the number here is the
/// number of marks, not a promise about what ⌃⌘T will do.
struct TypographyToolbarItem: View {
    @Environment(Workspace.self) private var workspace
    @Environment(SettingsStore.self) private var settings

    /// What VoiceOver says (§11).
    ///
    /// The accessibility tree of the running app read `AXButton desc="10"` — a
    /// number, for the one control §6.5 puts in the toolbar and the one that
    /// rewrites every suggestion in the document. A toolbar item takes its
    /// accessible name from the `Label`'s *title* and from nothing else:
    /// `.accessibilityLabel` on the item, on the button and on the label were
    /// each probed at count 10 and each left `AXDescription` at "10", and
    /// `AXHelp` comes back nil, so `.help(…)` does not carry it either. The
    /// title is therefore this sentence, and `CountOnly` below draws the
    /// number in its place.
    static func accessibilityName(count: Int) -> String {
        count == 1 ? "1 typography suggestion" : "\(count) typography suggestions"
    }

    var body: some View {
        let count = workspace.activeTab?.suggestions.count ?? 0
        Button {
            guard let tab = workspace.activeTab else { return }
            TypographyActions.fixTypography(tab, settings: settings, in: workspace)
        } label: {
            // The *title* is the sentence, and the style draws the number.
            Label(Self.accessibilityName(count: count),
                  systemImage: "textformat.abc.dottedunderline")
                .labelStyle(CountOnly(count: count))
        }
        .help(count == 1
              ? "1 typography suggestion — fix it"
              : "\(count) typography suggestions — fix them all")
        .disabled(workspace.activeTab == nil || count == 0)
    }
}

/// Icon plus the bare count, dropping the `Label`'s title from what is drawn.
///
/// The title still exists, which is the point: macOS takes a toolbar item's
/// accessible name from it and ignores `.accessibilityLabel` on the item, on
/// the button and on the label alike — probed in the running app at count 10,
/// where `AXDescription` stayed "10" through all three. Rendering the title
/// would put "10 typography suggestions" in the toolbar; rendering only the
/// count keeps §6.5's control the width it was.
private struct CountOnly: LabelStyle {
    let count: Int

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            Text("\(count)").monospacedDigit()
        }
    }
}
