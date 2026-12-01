import AppKit
import GoogleCalendarKit
import OSLog
import SwiftUI

@MainActor
final class AppController {
    let model: AppModel
    private(set) lazy var windows = WindowCoordinator { [unowned self] kind in self.makeWindow(kind) }

    private var statusItem: StatusItemController?
    private var menuController: StatusMenuController?
    private var systemEvents: SystemEventMonitor?
    private weak var onboardingFlow: OnboardingFlow?

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        var loadedAudio: AudioPlayer?
        do {
            loadedAudio = try AudioPlayer(bundle: bundle)
        } catch {
            Logger(subsystem: "Broadcast", category: "App")
                .error("Could not load bundled sound: \(error.localizedDescription)")
        }
        let connection = GoogleSetup.configuration(bundle: bundle).map { GoogleAccountConnection(configuration: $0) }
        model = AppModel(settings: SettingsStore(defaults: defaults), session: connection,
                         source: connection.map { GoogleCalendarClient(auth: $0.auth) }, audio: loadedAudio)
    }

    func start() {
        let engine = model.engine
        var actions = StatusMenuController.Actions()
        actions.willOpen = { [weak self] in self?.model.menuWillOpen() }
        actions.stopSound = { engine.stopSound() }
        actions.toggleSnooze = { id in engine.toggleSnooze(meetingID: id) }
        actions.joinMeeting = { NSWorkspace.shared.open($0) }
        actions.setUpCalendar = { [weak self] in self?.windows.open(.onboarding) }
        actions.setMutedForToday = { muted in engine.setMutedForRestOfToday(muted) }
        actions.setAlarmsEnabled = { enabled in engine.setAlarmsEnabled(enabled) }
        actions.openSettings = { [weak self] in self?.windows.open(.settings) }
        #if DEBUG
        actions.runDemoAlarm = { engine.runDemoAlarm() }
        actions.showOnboarding = { [weak self] in self?.windows.open(.onboarding) }
        #endif

        let menuController = StatusMenuController(actions: actions)
        self.menuController = menuController
        statusItem = StatusItemController(menu: menuController.menu)

        model.onChange = { [weak self] in self?.refreshUI() }
        model.onSignInNeeded = { [weak self] in
            self?.onboardingFlow?.sessionEnded()
            self?.windows.open(.onboarding)
        }
        systemEvents = SystemEventMonitor { [weak self] event in self?.handle(event) }
        model.sync.startPeriodicRefresh()
        model.start()
    }

    private func refreshUI() {
        statusItem?.display = model.engine.display
        menuController?.model = model.menuModel()
    }

    private func handle(_ event: SystemEventMonitor.Event) {
        if event == .timeZoneChanged {
            NSTimeZone.resetSystemTimeZone()
            menuController?.timeZone = .current
        }
        model.handle(event)
    }

    private func makeWindow(_ kind: AppWindow) -> NSWindow {
        let model = model
        switch kind {
        case .onboarding:
            let flow = OnboardingFlow(
                account: model.account, calendars: model.calendars, settings: model.settings,
                finalBeatOffset: model.engine.finalBeatOffset,
                playTestAlarm: { model.engine.startTestAlarm() },
                onFinish: { [weak self] in self?.windows.close(.onboarding) })
            onboardingFlow = flow
            return WindowCoordinator.makeWindow(for: kind, content: OnboardingView(flow: flow))
        case .settings:
            var actions = SettingsActions()
            actions.signIn = { Task { await model.account.signIn() } }
            actions.signOut = { Task { await model.signOut() } }
            actions.playTestAlarm = { model.engine.startTestAlarm() }
            actions.showWelcome = { [weak self] in self?.windows.open(.onboarding) }
            actions.setVolume = { model.setVolume($0) }
            let view = SettingsView(account: model.account, calendars: model.calendars, loginItem: LoginItemModel(),
                                    settings: model.settings, actions: actions)
            return WindowCoordinator.makeWindow(for: kind, content: view)
        case .about:
            return WindowCoordinator.makeWindow(for: kind, content: AboutView())
        }
    }
}
