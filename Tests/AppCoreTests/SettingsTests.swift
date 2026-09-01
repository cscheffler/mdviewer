import AppKit
import Foundation
import Testing
@testable import AppCore

// MARK: - §8.2 The number field

@Suite("Number fields and what counts as an edit (§8.2)")
struct NumberEditTests {
    private var numeric: [SettingDefinition] {
        SettingsCatalogue.all.filter { $0.value.number != nil }
    }

    /// §8.2: "Editing a field while 'This document' is selected creates an
    /// override; it never silently edits the global default" — and the
    /// converse, which is what broke: *not* editing must create nothing.
    ///
    /// Opening the Settings window seeds every field with its current value,
    /// which is a change to the field's text. Verified twice from a clean store
    /// on HEAD 2d34b11: clicking "Footnotes" in the sidebar and nothing else
    /// wrote `{"footnotes.marginWidth": 14}` — the default is 13.5 in a range
    /// of 6…30, the only non-integral default wide enough for the rounding rule
    /// to move. Under document scope it created `documents.json` and detached
    /// that document from the global default for good.
    ///
    /// Asserted over all of them, not just that one: the next 13.5 fails here
    /// rather than in someone's `documents.json`.
    @Test("Seeding a field with the value it already holds writes nothing")
    func seedingIsNotAnEdit() {
        for definition in numeric {
            let current = definition.value.number!
            #expect(NumberEdit.typing(SettingsCSS.format(current), current: current,
                                      definition: definition) == nil,
                    "\(definition.key) writes an override just for being looked at")
            #expect(NumberEdit.blurring(current, current: current, definition: definition) == nil,
                    "\(definition.key) writes an override when the field loses focus")
        }
    }

    @Test("A real edit is still written, and still constrained")
    func editsAreWritten() {
        let width = SettingsCatalogue.byKey["footnotes.marginWidth"]!
        #expect(NumberEdit.typing("20", current: 13.5, definition: width) == 20)
        // Out of range while typing is not yet an edit: a reader on their way
        // to 18 passes through 1.
        #expect(NumberEdit.typing("1", current: 13.5, definition: width) == nil)
        // …but on blur it is clamped rather than ignored.
        #expect(NumberEdit.blurring(1, current: 13.5, definition: width) == width.range?.lowerBound)
        // A wide range rounds; a narrow one keeps two places.
        let size = SettingsCatalogue.byKey["footnotes.size"]!
        #expect(NumberEdit.typing("0.95", current: 0.9, definition: size) == 0.95)
    }
}

/// Everything the Settings window says out loud.
@Suite("Settings copy (§8.2)")
struct SettingsCopyTests {
    /// The `note:` and `unavailable:` strings are rendered verbatim as row
    /// subtitles and read aloud by VoiceOver, and they were written for the
    /// spec's author: Settings opened on Page, whose first row read
    /// "Front Matter — Changes the DOM (§4.3)", and Footnotes ▸ Placement —
    /// the control BRIEF.md names most explicitly — was subtitled "Moves
    /// elements between parents (§3.5)". Eight of sixteen panes carried
    /// something like it.
    @Test("No setting explains itself to the reader in spec sections or implementation terms")
    func copyIsForTheReader() {
        let jargon = ["§", "DOM", "HSplitView", "NSTextView", "WKWebView",
                      "stylesheet", "custom property", "viewport"]
        for definition in SettingsCatalogue.all {
            for (kind, text) in [("note", definition.note),
                                 ("unavailable", definition.unavailable)] {
                guard let text else { continue }
                for term in jargon {
                    #expect(!text.contains(term),
                            "\(definition.key)'s \(kind) says “\(term)” to the reader: \(text)")
                }
            }
        }
    }
}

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

    /// §4.3's five ⚙ settings change the DOM and must not also travel the
    /// custom-property path.
    ///
    /// Asserted as behaviour, because the obvious assertion cannot fail:
    /// `vars["--" + definition.key]` looks up a *dotted* key, and no variable
    /// name contains a dot — so re-declaring `page.frontMatter` as
    /// `.variable("front-matter")`, the exact regression this guards, left the
    /// old test green.
    @Test("Changing a structural setting moves no CSS property")
    func structuralSettingsAreNotVariables() {
        let base = SettingsCSS.variables(from: defaults)
        for definition in SettingsCatalogue.all where definition.isStructural {
            var changed = defaults
            changed[definition.key] = SettingsCSSTests.alternative(to: definition)
            #expect(changed[definition.key] != defaults[definition.key],
                    "\(definition.key) was not actually changed")
            #expect(SettingsCSS.variables(from: changed) == base,
                    "\(definition.key) reached the CSS")
        }
        // Named rather than counted, so adding a sixth ⚙ setting is a decision
        // someone has to write down: §4.3's five, plus the collapsed callout,
        // which is a `<details open>` attribute and cannot be styling either.
        #expect(Set(SettingsCatalogue.all.filter(\.isStructural).map(\.key)) == [
            "page.frontMatter", "code.theme", "code.lineNumbers",
            "images.caption", "callouts.collapsed", "footnotes.placement",
        ])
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
        // Probe values rather than the defaults: an unset colour emits nothing,
        // so iterating the *default* emission skipped 25 of the 26 colour
        // variables this check exists to protect. Every setting is moved off its
        // default at once, which also brings out the composed values —
        // `--task-checkbox-tick` and the rest — that only exist for one choice.
        var probed = defaults
        for definition in SettingsCatalogue.all {
            probed[definition.key] = SettingsCSSTests.alternative(to: definition)
        }
        let emitted = SettingsCSS.variables(from: probed)
        // The mapper's own composed values reference a few variables in place
        // of the stylesheet; both count as a reader, and both configurations
        // count — `--table-borders: 0` names no width, so Borders → None is
        // exactly the case in which the width has nothing to reach.
        let composed = (Array(emitted.values) + Array(SettingsCSS.variables(from: defaults).values))
            .joined(separator: " ")
        for name in emitted.keys {
            // No `css.contains("\(bare):")` arm. `--text-align`'s bare name is a
            // CSS *property* name, so `text-align:` matched the declaration that
            // reads the variable rather than the reference to it, and the check
            // passed whether or not the variable was ever mentioned — for five
            // variables it was asserting nothing at all. The bridge arm is
            // narrowed to a quoted name for the same reason: `--measure` appears
            // there only in a comment.
            // Delimited: `var(--quote-padding` also matches a rule that reads
            // `var(--quote-paddingX)`, so a renamed variable stayed "used".
            // Every real reference is either `var(--x,` or `var(--x)`.
            let read = { (text: String) in
                text.contains("var(\(name),") || text.contains("var(\(name))")
            }
            #expect(read(css) || read(composed) || bridge.contains("\"\(name)\""),
                    "\(name) is emitted but nothing reads it")
        }
        #expect(emitted.count > 90, "only \(emitted.count) variables were probed")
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

    /// The stylesheet cannot make this distinction: `:only-child` counts
    /// element children, so `p > img:only-child` matches an image with a
    /// sentence wrapped around it too — which is how "block images only when
    /// the image is the paragraph" still broke every inline image.
    @Test("Only a paragraph that is an image is marked for a block image box")
    func imageOnlyParagraphIsMarked() {
        let alone = MarkdownPipeline.render("![alt](p.png)")
        #expect(alone.html.contains("<p class=\"image-block\""))

        // The case the marking exists to protect.
        let inline = MarkdownPipeline.render("Text with ![alt](p.png) inside.")
        #expect(!inline.html.contains("image-block"))
        // A row of badges is not one image either.
        let row = MarkdownPipeline.render("![a](a.png) ![b](b.png)")
        #expect(!row.html.contains("image-block"))
        // Captions take over the same paragraph, so the class must not double up.
        let captioned = MarkdownPipeline.render(
            "![alt](p.png)", options: RenderOptions(imageCaptions: true))
        #expect(captioned.html.contains("<figure"))
        #expect(!captioned.html.contains("image-block"))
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

    /// The other half of that guard, and the one that was missing: a face the
    /// picker *offers* and the resolver then discards is an enabled control
    /// that does nothing — five of the seven it used to offer (Georgia,
    /// Helvetica, Palatino, System Sans, System Serif) all came back as the
    /// same system monospace, and `SourceEditor` then skipped the repaint
    /// because nothing had changed.
    @Test("Every typeface the editor offers resolves to a different real face")
    func editorTypefacesAreUsable() {
        let choices = SettingsCatalogue.byKey["editor.font"]?.choices ?? []
        #expect(choices.count >= 3, "a picker of one is not a choice")
        var faces: Set<String> = []
        for choice in choices {
            let font = EditorSettings(fontChoice: choice, size: 15)
            #expect(font.font.isFixedPitch, "\(choice) is not fixed pitch")
            #expect(NSFont(name: EditorSettings.family(for: choice), size: 15) != nil,
                    "\(choice) names no face this machine has")
            faces.insert(font.font.fontName)
        }
        #expect(faces.count == choices.count,
                "\(choices.count) choices collapsed to \(faces.count) faces: \(faces.sorted())")
    }

    /// §8.5 and §4.3 have to reach every open document, not just the frontmost
    /// one. The handlers used to live in `DocumentPane`, which is built only for
    /// the active tab, and `onChange` fires on a *change* — so switching tabs
    /// re-read globals that had not moved and never ran: line numbers rendered
    /// in tab 1 and not in tab 2 from the same global, and a newly opened tab
    /// kept `RenderOptions()` and a 120 ms debounce whatever §8.5 said.
    @Test("A global reaches a document that is not on screen")
    func globalsReachEveryTab() {
        let settings = store()
        let workspace = Workspace()
        let a = workspace.newDocument()
        let b = workspace.newDocument()
        settings.set("code.lineNumbers", .flag(true), scope: .global, for: nil)
        settings.set("app.syncScroll", .flag(false), scope: .global, for: nil)
        settings.set("app.debounce", .number(40), scope: .global, for: nil)

        settings.pushSettings(to: workspace.tabs)

        for tab in [a, b] {
            #expect(tab.renderOptions.lineNumbers)
            #expect(!tab.sync.isEnabled)
            #expect(tab.renderDebounce == .milliseconds(40))
        }

        // …and a per-document override still wins on the document that holds it.
        settings.set("code.lineNumbers", .flag(false), scope: .document, for: b)
        settings.pushSettings(to: workspace.tabs)
        #expect(a.renderOptions.lineNumbers)
        #expect(!b.renderOptions.lineNumbers)
    }

    /// The value the push is keyed on has to move when a tab is *opened*, or a
    /// new tab is never pushed to at all — which is how one arrived with the
    /// built-in defaults rather than the reader's.
    @Test("Opening a document moves the value the push is keyed on")
    func openingATabMovesTheKey() {
        let settings = store()
        let workspace = Workspace()
        _ = workspace.newDocument()
        let before = settings.tabSettings(for: workspace.tabs)
        _ = workspace.newDocument()
        #expect(settings.tabSettings(for: workspace.tabs) != before)
    }

    /// §8.5's default export folder. It was marked `unavailable: "Export ships
    /// with M7."` — so the milestone that shipped the export left the reader
    /// looking at a permanently greyed-out field naming the milestone that had
    /// just shipped, while the app rewrote that same preference behind their
    /// back after every export.
    @Test("The default export folder is a setting the reader can actually set")
    func exportFolderIsSettable() throws {
        let definition = try #require(SettingsCatalogue.byKey["app.exportDirectory"])
        #expect(definition.unavailable == nil,
                "the field is greyed out: \(definition.unavailable ?? "")")

        let settings = SettingsStore()
        settings.set("app.exportDirectory", .text("~/Documents/Exports"), scope: .global, for: nil)
        #expect(settings.string("app.exportDirectory") == "~/Documents/Exports")
    }

    /// The generalisation of the row above, after the same defect turned up
    /// eight more times at M9.
    ///
    /// The M7 version of this guard looped over the catalogue asking whether
    /// the note contained the literal `"M7"`. It was inert for every one of the
    /// nine rows that then shipped saying "…ships with M9." and "…ships with
    /// M6." — a guard that goes green on the very end-state it exists to
    /// prevent. §14 makes M9 the last milestone, so *no* milestone is still to
    /// come and a note that defers to one is false whichever number it names.
    @Test("No disabled setting defers to a milestone")
    func nothingDefersToAMilestone() throws {
        let milestone = try Regex("\\bM[0-9]+\\b")
        for definition in SettingsCatalogue.all {
            guard let unavailable = definition.unavailable else { continue }
            #expect(unavailable.firstMatch(of: milestone) == nil,
                    "\(definition.key) defers to a milestone — \"\(unavailable)\" — but §14 ends at M9")
        }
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
