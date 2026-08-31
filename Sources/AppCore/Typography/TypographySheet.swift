import SwiftUI

/// §6.4's confirm mode: a walk through the substitutions showing before and
/// after in context, with the four choices that section names.
struct TypographySheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(SettingsStore.self) private var settings
    let session: TypographySession

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let current = session.current {
                comparison(for: current)
                Text(explanation(for: current))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Divider()
                choices
            } else {
                Text("Nothing left to review.")
                    .foregroundStyle(.secondary)
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { finish() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 560)
    }

    private var header: some View {
        HStack {
            Text("Fix Typography").font(.headline)
            Spacer()
            Text(session.progress).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func comparison(for substitution: Substitution) -> some View {
        let preview = session.preview(substitution)
        return VStack(alignment: .leading, spacing: 6) {
            row("Before", preview.before, .secondary)
            row("After", preview.after, .primary)
        }
    }

    private func row(_ label: String, _ text: String, _ tint: HierarchicalShapeStyle) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
            Text(text)
                .font(.body.monospaced())
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// §6.3 says the tool should say when it is unsure rather than guess.
    ///
    /// The rule's own label already names its context, so it is not repeated —
    /// "Curly quotes in prose, in prose" is what naming both produced.
    private func explanation(for substitution: Substitution) -> String {
        substitution.confidence == .low
            ? "\(substitution.rule.label) — ambiguous, so it is not applied automatically."
            : substitution.rule.label + "."
    }

    private var choices: some View {
        HStack {
            Button("Ignore in This Document") { session.ignoreInThisDocument() }
            Button("Apply All Like This") { session.applyAllLikeThis() }
            Spacer()
            Button("Skip") { session.skip() }
                .keyboardShortcut(.cancelAction)
            Button("Apply") { session.apply() }
                .keyboardShortcut(.defaultAction)
        }
    }

    private func finish() {
        let summary = session.commit()
        TypographyActions.remember(session.newIgnores, for: session.tab, in: settings)
        workspace.typographySession = nil
        workspace.notify("Typography fixed", summary)
    }
}
