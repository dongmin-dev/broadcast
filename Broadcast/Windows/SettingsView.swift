import SwiftUI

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
