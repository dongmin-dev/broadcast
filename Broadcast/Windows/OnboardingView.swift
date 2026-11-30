import SwiftUI

/// Placeholder; a later task fills in the onboarding flow.
struct OnboardingView: View {
    var onFinish: @MainActor () -> Void = {}

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: StatusItemRenderer.symbolName)
                .font(.system(size: 44))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Welcome to Broadcast")
                .font(.title.bold())
            Text("Broadcast plays a theme tune before your online meetings, so the music ends just as the meeting starts.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Get Started", action: onFinish)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(32)
        .frame(width: 460, height: 320)
    }
}

#Preview {
    OnboardingView()
}
