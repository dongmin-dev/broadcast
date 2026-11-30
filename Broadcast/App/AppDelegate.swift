import AppKit
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "Broadcast", category: "App")

    let windows = WindowCoordinator()
    let menuState = MenuStateStore()
    private(set) var audio: AudioPlayer?
    private(set) var statusItem: StatusItemController?
    private var menuController: StatusMenuController?
    private var alarmTextAndFlash: StatusItemDisplay = .idle
    private var dayObserver: NSObjectProtocol?
    #if DEBUG
    private var demo: DemoAlarm?
    #endif

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.mainMenu = MainMenu.make()
        guard !Self.isRunningTests else { return }

        do {
            audio = try AudioPlayer()
        } catch {
            log.error("Could not load bundled sound: \(error.localizedDescription)")
        }

        var actions = StatusMenuController.Actions()
        actions.willOpen = { [weak self] in self?.refreshMenuState() }
        actions.stopSound = { [weak self] in self?.stopSound() }
        actions.toggleSnooze = { [weak self] id in self?.menuState.toggleSnooze(meetingID: id) }
        actions.setMutedForToday = { [weak self] muted in self?.menuState.mutedForToday = muted }
        actions.setAlarmsEnabled = { [weak self] enabled in self?.menuState.alarmsEnabled = enabled }
        actions.openSettings = { [weak self] in self?.windows.open(.settings) }
        #if DEBUG
        actions.runDemoAlarm = { [weak self] in self?.demo?.start() }
        actions.showOnboarding = { [weak self] in self?.windows.open(.onboarding) }
        #endif

        let menuController = StatusMenuController(actions: actions)
        let statusItem = StatusItemController(menu: menuController.menu)
        self.menuController = menuController
        self.statusItem = statusItem

        menuState.onChange = { [weak self] model in
            guard let self else { return }
            self.menuController?.model = model
            self.statusItem?.display = self.alarmTextAndFlash.with(indicator: model.indicator)
        }
        menuState.setMeetings(StubMeetings.rest(ofDayAfter: .now))

        dayObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuState.publish() }
        }

        #if DEBUG
        demo = DemoAlarm(audio: audio) { [weak self] display in
            self?.showAlarm(display)
        }
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windows.open(.settings) }
        return true
    }

    private func showAlarm(_ display: StatusItemDisplay) {
        alarmTextAndFlash = display
        statusItem?.display = display.with(indicator: menuState.model.indicator)
        menuState.setPlaying(audio?.isPlaying ?? false)
    }

    private func refreshMenuState() {
        menuState.setPlaying(audio?.isPlaying ?? false)
        menuState.publish()
    }

    private func stopSound() {
        #if DEBUG
        if demo?.isRunning == true { demo?.stop() }
        #endif
        audio?.stop()
        menuState.setPlaying(false)
    }

    @objc func showSettingsWindow(_ sender: Any?) {
        windows.open(.settings)
    }

    @objc func showAboutWindow(_ sender: Any?) {
        windows.open(.about)
    }
}
