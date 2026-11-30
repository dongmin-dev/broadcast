import AppKit
import SwiftUI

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

@MainActor
final class WindowCoordinator: NSObject, NSWindowDelegate {
    typealias WindowFactory = @MainActor (AppWindow) -> NSWindow

    private let application: ApplicationActivating
    private let makeWindow: WindowFactory
    private let autosavePrefix: String
    private var windows: [AppWindow: NSWindow] = [:]

    private(set) var activationPolicy: NSApplication.ActivationPolicy = .accessory

    var openWindows: Set<AppWindow> { Set(windows.keys) }

    func isOpen(_ kind: AppWindow) -> Bool { windows[kind] != nil }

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

    func open(_ kind: AppWindow) {
        let window: NSWindow
        if let existing = windows[kind] {
            window = existing
        } else {
            window = makeWindow(kind)
            window.isReleasedWhenClosed = false
            window.delegate = self
            windows[kind] = window
            sizeToContentThenRestoreOrCentre(window, kind: kind)
        }
        updateActivationPolicy()
        application.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close(_ kind: AppWindow) {
        windows[kind]?.close()
    }

    func window(for kind: AppWindow) -> NSWindow? { windows[kind] }

    private func sizeToContentThenRestoreOrCentre(_ window: NSWindow, kind: AppWindow) {
        let name = autosaveName(for: kind)
        if let content = window.contentViewController?.view {
            content.layoutSubtreeIfNeeded()
            let fitting = content.fittingSize
            if fitting.width > 1, fitting.height > 1 { window.setContentSize(fitting) }
        }
        if !restoreSavedPosition(of: window, named: name, keepingSize: window.frame.size) {
            window.center()
        }
        window.setFrameAutosaveName(name)
    }

    private func restoreSavedPosition(of window: NSWindow, named name: NSWindow.FrameAutosaveName,
                                      keepingSize size: NSSize) -> Bool {
        guard window.setFrameUsingName(name) else { return false }
        let savedTop = window.frame.maxY
        let frame = NSRect(x: window.frame.minX, y: savedTop - size.height, width: size.width, height: size.height)
        window.setFrame(frame, display: false)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow,
              let kind = windows.first(where: { $0.value === closing })?.key
        else { return }
        closing.saveFrame(usingName: autosaveName(for: kind))
        // NSWindow rejects an autosave name still held by another (closed but alive) window.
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

    static let fixedSizeStyleWithoutMinimizeOrZoom: NSWindow.StyleMask = [.titled, .closable]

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
        window.styleMask = fixedSizeStyleWithoutMinimizeOrZoom
        if kind == .about {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        }
        window.identifier = NSUserInterfaceItemIdentifier("broadcast.\(kind.rawValue)")
        return window
    }
}
