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

    var body: some View {
        let count = workspace.activeTab?.suggestions.count ?? 0
        Button {
            guard let tab = workspace.activeTab else { return }
            TypographyActions.fixTypography(tab, settings: settings, in: workspace)
        } label: {
            // Title *and* icon: a toolbar shows the icon alone by default, and
            // the count is the whole point of the control.
            Label("\(count)", systemImage: "textformat.abc.dottedunderline")
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
        }
        .help(count == 1
              ? "1 typography suggestion — fix it"
              : "\(count) typography suggestions — fix them all")
        .disabled(workspace.activeTab == nil || count == 0)
    }
}
