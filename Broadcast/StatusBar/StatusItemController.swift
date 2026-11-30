import AppKit
import MediaAccessibility

/// How the red background behaves for a given flash setting.
enum BlinkPlan: Equatable {
    /// Normal look.
    case off
    /// Red stays lit (Reduce Motion or Dim Flashing Lights is on).
    case steadyRed
    /// Red switches on and off every `halfPeriod`.
    case blink(halfPeriod: Duration)

    static func plan(for flash: StatusItemDisplay.Flash, prefersSteady: Bool) -> BlinkPlan {
        guard let halfPeriod = flash.halfPeriod else { return .off }
        return prefersSteady ? .steadyRed : .blink(halfPeriod: halfPeriod)
    }
}

/// Reads the system settings that ask apps not to flash.
@MainActor
enum FlashAccessibility {
    static var prefersSteady: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || MADimFlashingLightsEnabled()
    }
}

/// Owns the `NSStatusItem` and renders a `StatusItemDisplay` into it.
/// `MenuBarExtra` cannot draw a background behind its label, so this uses
/// AppKit directly.
@MainActor
final class StatusItemController {
    private let statusItem: NSStatusItem
    private var blinkTask: Task<Void, Never>?
    private var redOn = true
    private var observers: [NSObjectProtocol] = []
    private let prefersSteady: @MainActor () -> Bool

    /// Assigning a new value re-renders immediately and (re)starts blinking.
    var display: StatusItemDisplay = .idle {
        didSet {
            guard display != oldValue else { return }
            if display.flash != oldValue.flash { restartBlinking() }
            render()
        }
    }

    init(menu: NSMenu, prefersSteady: @escaping @MainActor () -> Bool = { FlashAccessibility.prefersSteady }) {
        self.prefersSteady = prefersSteady
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "broadcast.status-item"
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageOnly
        render()

        let restart: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restartBlinking()
                self?.render()
            }
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main,
            using: restart))
        observers.append(NotificationCenter.default.addObserver(
            forName: Notification.Name(kMADimFlashingLightsChangedNotification as String), object: nil, queue: .main,
            using: restart))
    }

    isolated deinit {
        blinkTask?.cancel()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func render() {
        guard let button = statusItem.button else { return }
        let height = NSStatusBar.system.thickness
        button.image = StatusItemRenderer.image(for: display, redOn: redOn, height: height)
        button.title = ""
        button.setAccessibilityLabel(display.accessibilityLabel)
        button.toolTip = display.indicator.isSuppressed ? display.accessibilityLabel : nil
    }

    private func restartBlinking() {
        blinkTask?.cancel()
        blinkTask = nil
        redOn = true
        guard case .blink(let halfPeriod) = BlinkPlan.plan(for: display.flash, prefersSteady: prefersSteady())
        else { return }
        blinkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: halfPeriod)
                guard !Task.isCancelled, let self else { return }
                self.redOn.toggle()
                self.render()
            }
        }
    }
}
