import AppKit
import SwiftUI

/// The app's windows. The app is menu-bar only; these are the only windows.
enum AppWindow: String, CaseIterable, Sendable {
    case onboarding
    case settings
    case about

    var title: String {
        switch self {
        case .onboarding: "Welcome to Broadcast"
        case .settings: "Broadcast Settings"
        case .about: "About Broadcast"
        }
    }
}

/// The part of `NSApplication` the coordinator needs; swapped out in tests.
@MainActor
protocol ApplicationActivating: AnyObject {
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy)
    func activate()
}

@MainActor
final class SystemApplicationActivator: ApplicationActivating {
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        NSApplication.shared.setActivationPolicy(policy)
    }

    func activate() {
        NSApplication.shared.activate()
    }
}

/// Opens and tracks the Onboarding, Settings and About windows.
///
/// With no window open the app is an accessory (menu bar only, no Dock icon).
/// While any window is open it is a regular app (Dock icon, app menu) and is
/// brought to the front; when the last window closes it goes back to accessory.
///
/// Placement: a window reopens where it was last closed (frame autosave);
/// the first time, it is centred after its SwiftUI content has been laid out.
@MainActor
final class WindowCoordinator: NSObject, NSWindowDelegate {
    typealias WindowFactory = @MainActor (AppWindow) -> NSWindow

    private let application: ApplicationActivating
    private let makeWindow: WindowFactory
    private let autosavePrefix: String
    private var windows: [AppWindow: NSWindow] = [:]

    /// The policy most recently applied to the application.
    private(set) var activationPolicy: NSApplication.ActivationPolicy = .accessory

    var openWindows: Set<AppWindow> { Set(windows.keys) }

    func isOpen(_ kind: AppWindow) -> Bool { windows[kind] != nil }

    /// The policy that should apply for a given set of open windows.
    static func activationPolicy(forOpenWindows open: Set<AppWindow>) -> NSApplication.ActivationPolicy {
        open.isEmpty ? .accessory : .regular
    }

    init(
        application: ApplicationActivating = SystemApplicationActivator(),
        autosavePrefix: String = "broadcast",
        makeWindow: @escaping WindowFactory = WindowCoordinator.makeDefaultWindow
    ) {
        self.application = application
        self.autosavePrefix = autosavePrefix
        self.makeWindow = makeWindow
        super.init()
    }

    func autosaveName(for kind: AppWindow) -> NSWindow.FrameAutosaveName {
        "\(autosavePrefix).\(kind.rawValue)"
    }

    /// Shows the window (creating it if needed), shows the Dock icon and
    /// brings the app to the front.
    func open(_ kind: AppWindow) {
        let window: NSWindow
        if let existing = windows[kind] {
            window = existing
        } else {
            window = makeWindow(kind)
            window.isReleasedWhenClosed = false
            window.delegate = self
            windows[kind] = window
            place(window, kind: kind)
        }
        updateActivationPolicy()
        application.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Closes the window if it is open.
    func close(_ kind: AppWindow) {
        windows[kind]?.close()
    }

    func window(for kind: AppWindow) -> NSWindow? { windows[kind] }

    /// Sizes the window to its laid-out content, then restores the saved
    /// position or, if there is none, centres it.
    private func place(_ window: NSWindow, kind: AppWindow) {
        let name = autosaveName(for: kind)
        if let content = window.contentViewController?.view {
            content.layoutSubtreeIfNeeded()
            let fitting = content.fittingSize
            if fitting.width > 1, fitting.height > 1 { window.setContentSize(fitting) }
        }
        let size = window.frame.size
        if window.setFrameUsingName(name) {
            // Keep the saved position, but the current content's size.
            let top = window.frame.maxY
            window.setFrame(NSRect(x: window.frame.minX, y: top - size.height, width: size.width, height: size.height),
                            display: false)
        } else {
            window.center()
        }
        window.setFrameAutosaveName(name)
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow,
              let kind = windows.first(where: { $0.value === closing })?.key
        else { return }
        closing.saveFrame(usingName: autosaveName(for: kind))
        // Release the autosave name so the next window of this kind can use it.
        closing.setFrameAutosaveName("")
        closing.delegate = nil
        windows[kind] = nil
        updateActivationPolicy()
    }

    private func updateActivationPolicy() {
        let policy = Self.activationPolicy(forOpenWindows: openWindows)
        guard policy != activationPolicy else { return }
        activationPolicy = policy
        application.setActivationPolicy(policy)
    }

    // MARK: Default windows

    static func makeDefaultWindow(for kind: AppWindow) -> NSWindow {
        let hosting = NSHostingController(rootView: AnyView(EmptyView()))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        let close: @MainActor () -> Void = { [weak window] in window?.performClose(nil) }
        hosting.rootView = switch kind {
        case .onboarding: AnyView(OnboardingView(onFinish: close))
        case .settings: AnyView(SettingsView())
        case .about: AnyView(AboutView())
        }
        window.title = kind.title
        // Settings and About: no minimise/zoom (HIG: dim them for settings).
        window.styleMask = [.titled, .closable]
        if kind == .about {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        }
        window.identifier = NSUserInterfaceItemIdentifier("broadcast.\(kind.rawValue)")
        return window
    }
}
