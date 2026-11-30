import SwiftUI

/// Placeholder settings pane built from standard grouped-form controls; a
/// later task fills in real settings (calendar account, calendars, volume…).
struct SettingsView: View {
    var body: some View {
        Form {
            Section("Calendar") {
                LabeledContent("Google Account", value: "Not Connected")
            }
            Section("Alarms") {
                LabeledContent("Lead Time", value: "Set by the tune")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview {
    SettingsView()
}
