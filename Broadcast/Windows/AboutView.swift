import AppKit
import SwiftUI

/// Content of the About window. A tracked window (instead of the standard
/// About panel) so the Dock icon stays while it is open.
struct AboutView: View {
    var bundle: Bundle = .main

    private var version: String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("Broadcast")
                .font(.title2.bold())
            Text(version)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 48)
        .padding(.top, 8)
        .padding(.bottom, 28)
        .frame(minWidth: 280)
    }
}

#Preview {
    AboutView()
}
