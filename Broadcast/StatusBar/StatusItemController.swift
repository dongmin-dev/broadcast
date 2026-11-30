import AppKit
import MediaAccessibility

enum BlinkPlan: Equatable {
    case off
    case steadyRed
    case blink(redToggleInterval: Duration)

    static func plan(for flash: StatusItemDisplay.Flash, prefersSteady: Bool) -> BlinkPlan {
        guard let redToggleInterval = flash.redToggleInterval else { return .off }
        return prefersSteady ? .steadyRed : .blink(redToggleInterval: redToggleInterval)
    }
}

@MainActor
enum FlashAccessibility {
    static var prefersSteady: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || MADimFlashingLightsEnabled()
    }
}

// MenuBarExtra cannot draw a background behind its label, so this uses NSStatusItem.
@MainActor
final class StatusItemController {
    private let statusItem: NSStatusItem
    private var blinkTask: Task<Void, Never>?
    private var redOn = true
    private var observers: [NSObjectProtocol] = []
    private let prefersSteady: @MainActor () -> Bool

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
        guard case .blink(let redToggleInterval) = BlinkPlan.plan(for: display.flash, prefersSteady: prefersSteady())
        else { return }
        blinkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: redToggleInterval)
                guard !Task.isCancelled, let self else { return }
                self.redOn.toggle()
                self.render()
            }
        }
    }
}
