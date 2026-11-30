import AppKit
import Network

@MainActor
final class SystemEventMonitor {
    enum Event: Equatable, Sendable {
        case didWake
        case networkAvailable
        case dayChanged
        case timeZoneChanged
        case clockChanged
    }

    private let handler: @MainActor (Event) -> Void
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let pathMonitor = NWPathMonitor()
    private var networkWasAvailable: Bool?

    init(handler: @escaping @MainActor (Event) -> Void) {
        self.handler = handler
        observe(NSWorkspace.didWakeNotification, on: NSWorkspace.shared.notificationCenter, as: .didWake)
        observe(.NSCalendarDayChanged, on: .default, as: .dayChanged)
        observe(.NSSystemTimeZoneDidChange, on: .default, as: .timeZoneChanged)
        observe(.NSSystemClockDidChange, on: .default, as: .clockChanged)

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            MainActor.assumeIsolated { self?.networkStatusChanged(available: available) }
        }
        pathMonitor.start(queue: .main)
    }

    isolated deinit {
        pathMonitor.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    nonisolated static func becameAvailable(previously: Bool?, now: Bool) -> Bool {
        now && previously == false
    }

    private func networkStatusChanged(available: Bool) {
        let returned = Self.becameAvailable(previously: networkWasAvailable, now: available)
        networkWasAvailable = available
        if returned { handler(.networkAvailable) }
    }

    private func observe(_ name: Notification.Name, on center: NotificationCenter, as event: Event) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handler(event) }
        }
        observers.append((center, observer))
    }
}
