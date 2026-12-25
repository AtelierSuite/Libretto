import SwiftUI

struct GeneralSettingsPane: View {
    @State private var showsDarkMode = DocumentAppearance.showsDarkMode

    var body: some View {
        SettingsForm {
            SettingsRow(String(localized: "Settings.Documents")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(String(localized: "Settings.DarkMode"), isOn: $showsDarkMode)
                    SettingsNote(text: String(localized: "Settings.DarkMode.Note"))
                }
            }
        }
        .onChange(of: showsDarkMode) { DocumentAppearance.showsDarkMode = showsDarkMode }
    }
}
