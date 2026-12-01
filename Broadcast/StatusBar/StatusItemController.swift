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

@MainActor
protocol StatusItemSurface: AnyObject {
    var length: CGFloat { get set }
    func show(_ image: NSImage, accessibilityLabel: String, toolTip: String?)
}

// MenuBarExtra cannot draw a background behind its label, so this uses NSStatusItem.
@MainActor
final class SystemStatusItemSurface: StatusItemSurface {
    private let statusItem: NSStatusItem

    init(menu: NSMenu) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "broadcast.status-item"
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageOnly
    }

    var length: CGFloat {
        get { statusItem.length }
        set { statusItem.length = newValue }
    }

    func show(_ image: NSImage, accessibilityLabel: String, toolTip: String?) {
        guard let button = statusItem.button else { return }
        button.image = image
        button.title = ""
        button.setAccessibilityLabel(accessibilityLabel)
        button.toolTip = toolTip
    }
}

@MainActor
final class StatusItemController {
    private let surface: any StatusItemSurface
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

    convenience init(menu: NSMenu) {
        self.init(surface: SystemStatusItemSurface(menu: menu))
    }

    init(surface: any StatusItemSurface,
         prefersSteady: @escaping @MainActor () -> Bool = { FlashAccessibility.prefersSteady }) {
        self.surface = surface
        self.prefersSteady = prefersSteady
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
        let image = StatusItemRenderer.image(for: display, redOn: redOn, height: NSStatusBar.system.thickness)
        let width = ceil(image.size.width)
        if surface.length != width { surface.length = width }
        surface.show(image, accessibilityLabel: display.accessibilityLabel,
                     toolTip: display.indicator.isSuppressed ? display.accessibilityLabel : nil)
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
