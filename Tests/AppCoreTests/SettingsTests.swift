import Foundation
import Testing
@testable import AppCore

// MARK: - §8.1 Scope

@MainActor
@Suite("Global defaults and per-document overrides (§8.1)")
struct SettingsScopeTests {
    /// A store that cannot touch the real user defaults.
    private func store() -> SettingsStore {
        let suite = UserDefaults(suiteName: "mdviewer.tests.\(UUID().uuidString)")!
        return SettingsStore(defaults: suite)
    }

    private func tab() -> TabModel { Workspace().newDocument() }

    @Test("A document's record holds only the keys it overrides")
    func recordIsSparse() {
        let settings = store()
        let tab = tab()
        settings.set("body.size", .number(20), scope: .document, for: tab)

        #expect(tab.settingOverrides.count == 1)
        #expect(tab.settingOverrides["body.size"] == .number(20))
        // Not a snapshot of everything else.
        #expect(tab.settingOverrides["body.lineHeight"] == nil)
    }

    /// The reason §8.1 stores overrides sparsely rather than snapshotting the
    /// effective values: a later change to a global must still reach every
    /// document that never overrode that key.
    @Test("A global change reaches a document that overrode something else")
    func globalsStillTrack() {
        let settings = store()
        let tab = tab()
        settings.set("body.size", .number(20), scope: .document, for: tab)
        settings.set("body.lineHeight", .number(2.0), scope: .global, for: nil)

        #expect(settings.effective("body.lineHeight", for: tab) == .number(2.0))
        #expect(settings.effective("body.size", for: tab) == .number(20))
    }

    @Test("An override shadows the global, and reverting restores tracking")
    func revertResumesTracking() {
        let settings = store()
        let tab = tab()
        settings.set("body.size", .number(11), scope: .global, for: nil)
        settings.set("body.size", .number(20), scope: .document, for: tab)
        #expect(settings.effective("body.size", for: tab) == .number(20))

        settings.revert("body.size", for: tab)
        #expect(tab.settingOverrides["body.size"] == nil)
        #expect(settings.effective("body.size", for: tab) == .number(11))

        // Reverting must drop the override, not copy today's global into it —
        // otherwise the row stops following later changes.
        settings.set("body.size", .number(9), scope: .global, for: nil)
        #expect(settings.effective("body.size", for: tab) == .number(9))
    }

    @Test("Editing under document scope never writes the global")
    func documentScopeLeavesGlobalsAlone() {
        let settings = store()
        let tab = tab()
        let before = settings.global("body.size")
        settings.set("body.size", .number(29), scope: .document, for: tab)
        #expect(settings.global("body.size") == before)
    }

    @Test("Editor and application settings have no per-document form")
    func editorSettingsAreGlobalOnly() {
        let settings = store()
        let tab = tab()
        #expect(!settings.isOverridable("editor.size"))
        #expect(!settings.isOverridable("app.syncScroll"))

        settings.set("editor.size", .number(22), scope: .document, for: tab)
        #expect(tab.settingOverrides.isEmpty)
        #expect(settings.effective("editor.size", for: tab) == SettingsStore.default("editor.size"))
    }

    @Test("Saving a document's settings as global promotes only its overrides")
    func promoteMovesOnlyOverrides() {
        let settings = store()
        let tab = tab()
        settings.set("body.size", .number(20), scope: .document, for: tab)
        let untouched = settings.global("body.lineHeight")

        settings.promoteDocumentToGlobal(tab)

        #expect(settings.global("body.size") == .number(20))
        #expect(settings.global("body.lineHeight") == untouched)
        // The values on screen are unchanged; they are simply everyone's now.
        #expect(tab.settingOverrides.isEmpty)
        #expect(settings.effective("body.size", for: tab) == .number(20))
    }

    @Test("Resetting a document drops every override at once")
    func resetDocument() {
        let settings = store()
        let tab = tab()
        settings.set("body.size", .number(20), scope: .document, for: tab)
        settings.set("page.measure", .number(60), scope: .document, for: tab)
        settings.resetDocument(tab)
        #expect(tab.settingOverrides.isEmpty)
    }

    @Test("Two documents override independently")
    func documentsAreIndependent() {
        let settings = store()
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        settings.set("body.size", .number(20), scope: .document, for: a)

        #expect(settings.effective("body.size", for: b) == SettingsStore.default("body.size"))
        #expect(settings.effective("body.size", for: a) == .number(20))
    }

    @Test("Globals survive a new store over the same defaults")
    func globalsPersist() {
        let suite = UserDefaults(suiteName: "mdviewer.tests.\(UUID().uuidString)")!
        let first = SettingsStore(defaults: suite)
        first.set("body.size", .number(19), scope: .global, for: nil)
        #expect(SettingsStore(defaults: suite).global("body.size") == .number(19))
    }
}

// MARK: - §8.3 CSS mapping

@Suite("Settings to CSS custom properties (§8.3, §4.3)")
struct SettingsCSSTests {
    private var defaults: [String: SettingValue] {
        Dictionary(uniqueKeysWithValues: SettingsCatalogue.all.map { ($0.key, $0.value) })
    }

    @Test("The default settings produce a non-empty variable set")
    func notVacuous() {
        let vars = SettingsCSS.variables(from: defaults)
        #expect(vars.count > 50, "only \(vars.count) variables")
        #expect(vars["--base-size"] == "16px")
        #expect(vars["--line-height"] == "1.65")
    }

    /// The whole point of the mapping. If a key is wired to the wrong variable
    /// name, or to none at all, its value cannot change the page — and no
    /// existence assertion would notice.
    @Test("Changing any rendering setting changes the emitted CSS")
    func everySettingReachesTheCSS() {
        let base = SettingsCSS.variables(from: defaults)
        for definition in SettingsCatalogue.all {
            guard case .variable = definition.effect else { continue }
            var changed = defaults
            changed[definition.key] = Self.alternative(to: definition)
            let after = SettingsCSS.variables(from: changed)
            #expect(after != base, "\(definition.key) changed nothing in the CSS")
        }
    }

    /// A different value of the same kind, so the comparison above is testing
    /// the mapping rather than a type mismatch.
    static func alternative(to definition: SettingDefinition) -> SettingValue {
        switch definition.value {
        case .number(let n):
            let range = definition.range ?? 0...100
            return .number(n == range.upperBound ? range.lowerBound : range.upperBound)
        case .flag(let on): return .flag(!on)
        case .colour(let hex): return .colour(hex == "#123456" ? "#654321" : "#123456")
        case .text: return .text("something else")
        case .choice(let c):
            let options = definition.choices ?? [c]
            return .choice(options.first { $0 != c } ?? c + "-other")
        }
    }

    /// An unset colour must emit nothing, so the stylesheet's fallback — which
    /// is appearance-aware — stays in force. Emitting an empty value would be
    /// an invalid declaration; emitting a resolved colour would freeze the page
    /// in one appearance.
    @Test("An unset colour emits no property at all")
    func unsetColourIsAbsent() {
        var values = defaults
        values["links.colour"] = .colour("")
        #expect(SettingsCSS.variables(from: values)["--link-colour"] == nil)

        values["links.colour"] = .colour("#ff0000")
        #expect(SettingsCSS.variables(from: values)["--link-colour"] == "#ff0000")
    }

    /// CSS cannot branch on `true`, so every flag has to resolve to the value
    /// its property actually takes — and the on and off values have to differ,
    /// or the toggle does nothing.
    @Test("No flag reaches the CSS as a boolean, and both states differ")
    func flagsBecomePropertyValues() {
        for definition in SettingsCatalogue.all {
            guard case .flag = definition.value,
                  case .variable(let name, _) = definition.effect else { continue }
            var on = defaults, off = defaults
            on[definition.key] = .flag(true)
            off[definition.key] = .flag(false)
            let onValue = SettingsCSS.variables(from: on)["--" + name]
            let offValue = SettingsCSS.variables(from: off)["--" + name]
            for value in [onValue, offValue] {
                #expect(value != nil, "\(definition.key) emitted nothing")
                #expect(!["true", "false"].contains(value ?? ""),
                        "\(definition.key) emitted the boolean \(value ?? "")")
            }
            #expect(onValue != offValue, "\(definition.key) emits the same value either way")
        }
    }

    @Test("A typeface resolves to a stack with a generic family, not a bare name")
    func fontsResolveToStacks() {
        for choice in SettingsCatalogue.fontChoices {
            var values = defaults
            values["body.font"] = .choice(choice)
            let stack = SettingsCSS.variables(from: values)["--body-font"] ?? ""
            #expect(stack.contains(","), "\(choice) produced no fallbacks: \(stack)")
            #expect(
                ["sans-serif", "serif", "monospace"].contains { stack.hasSuffix($0) },
                "\(choice) does not end in a generic family: \(stack)"
            )
        }
    }

    @Test("Structural settings are never emitted as properties")
    func structuralSettingsAreNotVariables() {
        let vars = SettingsCSS.variables(from: defaults)
        for definition in SettingsCatalogue.all where definition.isStructural {
            #expect(vars["--\(definition.key)"] == nil)
        }
        #expect(vars["--code-theme"] == nil)
    }

    /// A variable nothing reads is a setting that does nothing. The stylesheet
    /// is the contract, so it is checked against the catalogue rather than
    /// trusted.
    @Test("Every emitted variable is read by the stylesheet")
    func everyVariableIsUsed() throws {
        let root = try #require(Bundle.module.resourceURL)
        let css = try String(contentsOf: root.appendingPathComponent("preview/base.css"),
                             encoding: .utf8)
        // The page's script reads one of them directly — the width at which
        // margin notes stop fitting is a number it compares against, not
        // something CSS can act on.
        let bridge = try String(contentsOf: root.appendingPathComponent("preview/bridge.js"),
                                encoding: .utf8)
        // The mapper's own composed values reference a few variables in place
        // of the stylesheet; both count as a reader.
        let composed = SettingsCSS.variables(from: defaults).values.joined(separator: " ")
        for name in SettingsCSS.variables(from: defaults).keys {
            let bare = name.dropFirst(2)
            #expect(css.contains("var(\(name)") || composed.contains("var(\(name)")
                        || css.contains("\(bare):") || bridge.contains("\(name)"),
                    "\(name) is emitted but nothing reads it")
        }
    }

    @Test("A user-typed quote in a text setting cannot break out of the value")
    func textIsQuoted() {
        var values = defaults
        values["footnotes.heading"] = .text("My \"Notes\"")
        let value = SettingsCSS.variables(from: values)["--footnote-heading"] ?? ""
        #expect(value == "\"My \\\"Notes\\\"\"")
    }

    @Test("An empty footnote heading still yields a usable label")
    func emptyHeadingFallsBack() {
        var values = defaults
        values["footnotes.heading"] = .text("")
        #expect(SettingsCSS.variables(from: values)["--footnote-heading"] == "\"Footnotes\"")
    }

    @Test("Numbers carry their unit, and integers stay integral")
    func unitsAndFormatting() {
        var values = defaults
        values["body.size"] = .number(18)
        values["page.measure"] = .number(37.5)
        let vars = SettingsCSS.variables(from: values)
        #expect(vars["--base-size"] == "18px")
        #expect(vars["--measure"] == "37.5rem")
    }
}

// MARK: - §8.3 structural settings

@MainActor
@Suite("Structural settings change the markup (§4.3)")
struct StructuralSettingsTests {
    private let source = """
    ---
    title: Notes
    author: Carl
    ---

    # Heading

    ```swift
    let a = 1
    let b = 2
    ```

    ![A caption](picture.png)

    > [!NOTE]
    > Body text.
    """

    @Test("Front matter appears only when the setting asks for it")
    func frontMatter() {
        #expect(!MarkdownPipeline.render(source).html.contains("front-matter"))
        let shown = MarkdownPipeline.render(source, options: RenderOptions(showFrontMatter: true))
        #expect(shown.html.contains("id=\"front-matter\""))
        #expect(shown.html.contains("Notes"))
        #expect(shown.html.contains("author"))
    }

    @Test("Line numbers mark the block for the page to build a gutter")
    func lineNumbers() {
        #expect(!MarkdownPipeline.render(source).html.contains("line-numbers"))
        let on = MarkdownPipeline.render(source, options: RenderOptions(lineNumbers: true))
        #expect(on.html.contains("<pre class=\"line-numbers\""))
    }

    @Test("A caption wraps only an image that is the whole paragraph")
    func captions() {
        let on = MarkdownPipeline.render(source, options: RenderOptions(imageCaptions: true))
        #expect(on.html.contains("<figcaption>A caption</figcaption>"))

        // An image inside a sentence must stay inline: a `<figure>` inside a
        // `<p>` closes the paragraph and splits the sentence around it.
        let inline = MarkdownPipeline.render(
            "Text with ![alt](p.png) inside.", options: RenderOptions(imageCaptions: true))
        #expect(!inline.html.contains("<figure"))
        #expect(inline.html.contains("<p"))
    }

    @Test("Collapsed-by-default applies only where the source did not say")
    func calloutCollapse() {
        let open = MarkdownPipeline.render(source)
        #expect(open.html.contains("<details open>"))

        let collapsed = MarkdownPipeline.render(
            source, options: RenderOptions(calloutsCollapsed: true))
        #expect(collapsed.html.contains("<details>"))

        // An explicit marker in the document wins over the setting.
        let explicit = MarkdownPipeline.render(
            "> [!NOTE]+\n> Body.", options: RenderOptions(calloutsCollapsed: true))
        #expect(explicit.html.contains("<details open>"))
    }

    /// Waits on the condition rather than on the clock. The WebKit suites run
    /// alongside these and hold the main actor for seconds at a time, so a
    /// fixed sleep resumes long before the render's own continuation is
    /// scheduled — which is a flake, not a failure.
    private func settle(
        until condition: @MainActor () -> Bool, within limit: Duration = .seconds(20)
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for the render")
    }

    @Test("Changing a structural setting re-renders the document")
    func structuralChangeRerenders() async throws {
        let tab = Workspace().newDocument()
        tab.document.replaceText(source)
        tab.scheduleRender(debounce: .zero)
        try await settle { tab.rendered != nil }
        let before = try #require(tab.rendered?.html)
        #expect(!before.contains("front-matter"))

        tab.renderOptions = RenderOptions(showFrontMatter: true)
        try await settle { tab.rendered?.html.contains("front-matter") == true }

        #expect(tab.rendered?.html != before)
    }

    @Test("Assigning the same options does not re-render")
    func unchangedOptionsAreIgnored() async throws {
        let tab = Workspace().newDocument()
        tab.document.replaceText(source)
        tab.renderOptions = RenderOptions(lineNumbers: true)
        try await settle { tab.rendered != nil }
        let generation = tab.renderGeneration

        tab.renderOptions = RenderOptions(lineNumbers: true)
        #expect(tab.renderGeneration == generation)
    }
}

// MARK: - The resolved values the panes consume

@MainActor
@Suite("Resolved settings reach the panes")
struct ResolvedSettingsTests {
    private func store() -> SettingsStore {
        SettingsStore(defaults: UserDefaults(suiteName: "mdviewer.tests.\(UUID().uuidString)")!)
    }

    @Test("A per-document override reaches the preview's style")
    func previewStyleFollowsTheDocument() {
        let settings = store()
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        settings.set("body.size", .number(24), scope: .document, for: a)

        #expect(settings.previewStyle(for: a).variables["--base-size"] == "24px")
        #expect(settings.previewStyle(for: b).variables["--base-size"] == "16px")
    }

    @Test("Footnote placement and syntax theme travel beside the properties")
    func nonPropertySettings() {
        let settings = store()
        settings.set("footnotes.placement", .choice("margin"), scope: .global, for: nil)
        settings.set("code.theme", .choice("github-dark"), scope: .global, for: nil)
        let style = settings.previewStyle(for: nil)
        #expect(style.footnoteMode == "margin")
        #expect(style.syntaxTheme == "github-dark")
        #expect(style.variables["--footnote-placement"] == nil)
    }

    @Test("Structural settings resolve per document")
    func renderOptionsPerDocument() {
        let settings = store()
        let tab = Workspace().newDocument()
        settings.set("code.lineNumbers", .flag(true), scope: .document, for: tab)
        #expect(settings.renderOptions(for: tab).lineNumbers)
        #expect(!settings.renderOptions(for: nil).lineNumbers)
    }

    /// §5 keeps the source pane a fixed-pitch grid whatever §8.4 is set to.
    @Test("A proportional typeface cannot reach the source pane")
    func editorFontStaysMonospaced() {
        var editor = EditorSettings(fontChoice: "Georgia", size: 15)
        #expect(editor.font.isFixedPitch)
        editor = EditorSettings(fontChoice: "Menlo", size: 15)
        #expect(editor.font.isFixedPitch)
        #expect(editor.font.pointSize == 15)
    }

    @Test("Every setting the window can present has a definition behind it")
    func catalogueIsWellFormed() {
        #expect(SettingsCatalogue.all.count == SettingsCatalogue.byKey.count, "duplicate key")
        for definition in SettingsCatalogue.all {
            if case .number = definition.value {
                let range = definition.range
                #expect(range != nil, "\(definition.key) is a number with no range")
                if let range, let n = definition.value.number {
                    #expect(range.contains(n), "\(definition.key) default is outside its range")
                }
            }
            if case .choice(let c) = definition.value {
                #expect(definition.choices?.contains(c) == true,
                        "\(definition.key) default is not one of its choices")
            }
        }
    }
}
