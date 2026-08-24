import SwiftUI

/// The `Settings` scene (Cmd-,). `@AppStorage` persists to UserDefaults,
/// keyed under the app's bundle identifier.
public struct SettingsView: View {
    @AppStorage("showDetailBackground") private var showDetailBackground = true
    @AppStorage("fontSize") private var fontSize = 13.0

    public init() {}

    public var body: some View {
        TabView {
            Form {
                Toggle("Translucent detail background", isOn: $showDetailBackground)
                Slider(value: $fontSize, in: 9...24, step: 1) {
                    Text("Font size: \(Int(fontSize))pt")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 420, height: 220)
    }
}
