import SwiftUI

/// The Settings window (§8.2).
///
/// The rule the whole layout serves: **editing under "This document" must never
/// silently edit the global defaults.** So the scope selector is always on
/// screen rather than tucked in a menu, an inherited row says so and shows what
/// it inherits, an overridden row is marked and carries its own revert, and the
/// settings a document cannot override are shown *disabled with a reason*
/// rather than hidden — an absent control reads as a missing feature.
public struct SettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(Workspace.self) private var workspace
    @State private var group: SettingGroup = .page

    public init() {}

    /// §8.2: scope follows the active tab. With no document open there is
    /// nothing to scope to, so only the global side exists.
    private var tab: TabModel? { workspace.activeTab }

    public var body: some View {
        @Bindable var settings = settings
        NavigationSplitView {
            List(SettingGroup.allCases, id: \.self, selection: $group) { group in
                Label(group.label, systemImage: icon(group)).tag(group)
            }
            .navigationSplitViewColumnWidth(min: 168, ideal: 178, max: 220)
        } detail: {
            VStack(spacing: 0) {
                header
                Divider()
                Form {
                    Section {
                        ForEach(SettingsCatalogue.definitions(in: group), id: \.key) { definition in
                            SettingRow(definition: definition, tab: tab)
                        }
                    } footer: {
                        if !group.isOverridable {
                            Text("\(group.label) settings apply to the whole application.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(minWidth: 720, minHeight: 460)
        // §8.2 opens on Global defaults. A window reopened after editing one
        // document's settings would otherwise still be pointed at that
        // document, and the first edit would land somewhere unexpected.
        .onAppear { settings.scope = .global }
        // Scoping to a document that is no longer open would write overrides
        // nothing can display.
        .onChange(of: tab?.id) { if tab == nil { settings.scope = .global } }
    }

    private var header: some View {
        @Bindable var settings = settings
        return VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $settings.scope) {
                Text("Global defaults").tag(SettingScope.global)
                Text(tab.map { "This document — \($0.fileName)" } ?? "This document")
                    .tag(SettingScope.document)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(tab == nil)

            HStack {
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                if settings.scope == .document, let tab {
                    Button("Reset Document to Global") { settings.resetDocument(tab) }
                        .disabled(tab.settingOverrides.isEmpty)
                    Button("Save as Global Defaults") { settings.promoteDocumentToGlobal(tab) }
                        .disabled(tab.settingOverrides.isEmpty)
                } else {
                    Button("Reset All to Built-in Defaults") { settings.resetAllGlobals() }
                        .disabled(settings.globals.isEmpty)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var explanation: String {
        guard settings.scope == .document else {
            return "Changes apply to every document that has not overridden them."
        }
        let count = tab?.settingOverrides.count ?? 0
        return count == 0
            ? "This document uses the global defaults. Changing a setting here overrides it for this document only."
            : "\(count) setting\(count == 1 ? "" : "s") overridden for this document."
    }

    private func icon(_ group: SettingGroup) -> String {
        switch group {
        case .page: "doc.richtext"
        case .body: "textformat"
        case .headings: "textformat.size.larger"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .lists: "list.bullet"
        case .tables: "tablecells"
        case .quotes: "text.quote"
        case .callouts: "exclamationmark.bubble"
        case .links: "link"
        case .images: "photo"
        case .maths: "function"
        case .footnotes: "text.append"
        case .rules: "minus"
        case .editor: "square.and.pencil"
        case .application: "gearshape"
        }
    }
}

/// One setting, in whichever scope the window is showing.
private struct SettingRow: View {
    @Environment(SettingsStore.self) private var settings
    let definition: SettingDefinition
    let tab: TabModel?

    private var scope: SettingScope { settings.scope }

    /// §8.1: a document cannot override editor or application settings.
    private var isEditable: Bool {
        guard definition.unavailable == nil else { return false }
        return scope == .global || (settings.isOverridable(definition.key) && tab != nil)
    }

    private var isOverridden: Bool {
        scope == .document && settings.isOverridden(definition.key, for: tab)
    }

    /// Under document scope an unoverridden row shows the *inherited* value, so
    /// it reads as what the document actually renders with.
    private var value: SettingValue {
        scope == .global ? settings.global(definition.key)
                         : settings.effective(definition.key, for: tab)
    }

    private var binding: Binding<SettingValue> {
        Binding(
            get: { value },
            set: { settings.set(definition.key, $0, scope: scope, for: tab) }
        )
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                SettingControl(definition: definition, value: binding)
                    .disabled(!isEditable)
                // The revert control §8.2 asks for. It drops the override
                // rather than writing the global's value, so the row goes back
                // to *tracking* the global instead of copying today's value.
                Button {
                    settings.revert(definition.key, for: tab)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Revert to the global default")
                .opacity(isOverridden ? 1 : 0)
                .disabled(!isOverridden)
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(definition.label)
                    if isOverridden {
                        Text("Overridden")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.16), in: Capsule())
                    }
                }
                if let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            }
            // Inherited rows sit lighter than overridden ones, so which values
            // this document owns is legible without reading a single label.
            .foregroundStyle(scope == .document && !isOverridden ? .secondary : .primary)
        }
    }

    private var reason: String? {
        if let unavailable = definition.unavailable { return unavailable }
        if scope == .document && !settings.isOverridable(definition.key) {
            return "Applies to the whole application — switch to Global defaults to change it."
        }
        if scope == .document && !isOverridden {
            return "From global defaults" + inheritedSuffix
        }
        return definition.note
    }

    private var inheritedSuffix: String {
        switch settings.global(definition.key) {
        case .flag(let on): ": \(on ? "on" : "off")"
        case .number(let n): ": \(SettingsCSS.format(n))"
        case .choice(let c), .text(let c): c.isEmpty ? "" : ": \(c)"
        case .colour(let hex): hex.isEmpty ? ": automatic" : ": \(hex)"
        }
    }
}

/// The control for one value kind. Split out so `SettingRow` holds the scope
/// logic and this holds only the editing.
private struct SettingControl: View {
    let definition: SettingDefinition
    @Binding var value: SettingValue

    var body: some View {
        switch value {
        case .flag(let on):
            Toggle("", isOn: Binding(get: { on }, set: { value = .flag($0) }))
                .labelsHidden()

        case .choice(let choice):
            Picker("", selection: Binding(get: { choice }, set: { value = .choice($0) })) {
                ForEach(definition.choices ?? [choice], id: \.self) { option in
                    Text(label(for: option)).tag(option)
                }
            }
            .labelsHidden()
            .frame(width: 190)

        case .number(let n):
            HStack(spacing: 8) {
                if let range = definition.range {
                    Slider(value: Binding(get: { n }, set: { value = .number(rounded($0)) }),
                           in: range)
                        .frame(width: 130)
                }
                TextField("", value: Binding(get: { n }, set: { value = .number($0) }),
                          format: .number.precision(.fractionLength(0...2)))
                    .labelsHidden()
                    .frame(width: 58)
                    .multilineTextAlignment(.trailing)
            }

        case .text(let text):
            TextField("", text: Binding(get: { text }, set: { value = .text($0) }))
                .labelsHidden()
                .frame(width: 190)

        case .colour(let hex):
            HStack(spacing: 6) {
                ColorPicker("", selection: Binding(
                    get: { Color(hex: hex) ?? .accentColor },
                    set: { value = .colour($0.hexString) }
                ))
                .labelsHidden()
                // An unset colour is not black — it is "follow the appearance"
                // (SettingsCSS emits nothing for it), and the row has to say so
                // or every unset colour looks deliberately set to black.
                Text(hex.isEmpty ? "Automatic" : hex)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .frame(width: 74, alignment: .leading)
                Button("Clear") { value = .colour("") }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .opacity(hex.isEmpty ? 0 : 1)
                    .disabled(hex.isEmpty)
            }
        }
    }

    /// Sliders over integral ranges should not produce 599.7 for a font weight.
    private func rounded(_ n: Double) -> Double {
        guard let range = definition.range else { return n }
        return range.upperBound - range.lowerBound >= 20 ? n.rounded() : (n * 100).rounded() / 100
    }

    private func label(for option: String) -> String {
        switch option {
        case "auto": "Automatic"
        case "renderedLeft": "Rendered Left"
        case "renderedRight": "Rendered Right"
        case "sourceOnly": "Source Only"
        case "renderedOnly": "Rendered Only"
        case "endOfDocument": "End of Document"
        case "afterBlock": "After Block"
        case "margin": "Margin"
        case "github": "GitHub Light"
        case "github-dark": "GitHub Dark"
        case "hidden": "Hidden"
        case "metadata": "Show as Metadata"
        default: option.prefix(1).uppercased() + option.dropFirst()
        }
    }
}

// MARK: - Colour conversion

extension Color {
    init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("#") else { return nil }
        text.removeFirst()
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    /// sRGB hex, because that is what reaches the CSS and the M6 store. A
    /// Color built from a semantic AppKit colour has no components until it is
    /// resolved, so it is converted through `NSColor` rather than assumed.
    var hexString: String {
        let native = NSColor(self).usingColorSpace(.sRGB) ?? .black
        let channel = { (v: CGFloat) in Int((v * 255).rounded()) }
        return String(format: "#%02X%02X%02X",
                      channel(native.redComponent),
                      channel(native.greenComponent),
                      channel(native.blueComponent))
    }
}
