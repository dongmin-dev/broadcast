import AppKit
import BroadcastCore
import GoogleCalendarKit
import OSLog
import SwiftUI

@MainActor
final class AppController {
    let settings: SettingsStore
    let account: AccountModel
    let calendars: CalendarChoiceModel
    let sync: CalendarSync
    let engine: AlarmEngine
    let loginItem: LoginItemModel
    private let audio: AudioPlayer?
    private(set) lazy var windows = WindowCoordinator { [unowned self] kind in self.makeWindow(kind) }

    private var statusItem: StatusItemController?
    private var menuController: StatusMenuController?
    private var systemEvents: SystemEventMonitor?
    private var signedInEmail: String?

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        settings = SettingsStore(defaults: defaults)
        var loadedAudio: AudioPlayer?
        do {
            loadedAudio = try AudioPlayer(bundle: bundle)
        } catch {
            Logger(subsystem: "Broadcast", category: "App")
                .error("Could not load bundled sound: \(error.localizedDescription)")
        }
        audio = loadedAudio
        audio?.volume = settings.volume

        let auth = GoogleSetup.configuration(bundle: bundle).map { GoogleAuth(configuration: $0) }
        let client = auth.map { GoogleCalendarClient(auth: $0) }
        account = AccountModel(session: auth)
        calendars = CalendarChoiceModel(source: client, settings: settings)
        sync = CalendarSync(source: client, settings: settings)
        engine = AlarmEngine(audio: audio, settings: settings)
        loginItem = LoginItemModel()
        signedInEmail = account.email
    }

    func start() {
        var actions = StatusMenuController.Actions()
        actions.willOpen = { [weak self] in self?.menuWillOpen() }
        actions.stopSound = { [weak self] in self?.engine.stopSound() }
        actions.toggleSnooze = { [weak self] id in self?.engine.toggleSnooze(meetingID: id) }
        actions.joinMeeting = { NSWorkspace.shared.open($0) }
        actions.setUpCalendar = { [weak self] in self?.windows.open(.onboarding) }
        actions.setMutedForToday = { [weak self] muted in self?.engine.setMutedForRestOfToday(muted) }
        actions.setAlarmsEnabled = { [weak self] enabled in self?.engine.setAlarmsEnabled(enabled) }
        actions.openSettings = { [weak self] in self?.windows.open(.settings) }
        #if DEBUG
        actions.runDemoAlarm = { [weak self] in self?.engine.runDemoAlarm() }
        actions.showOnboarding = { [weak self] in self?.windows.open(.onboarding) }
        #endif

        let menuController = StatusMenuController(actions: actions)
        self.menuController = menuController
        statusItem = StatusItemController(menu: menuController.menu)

        engine.onChange = { [weak self] in self?.refreshUI() }
        sync.onMeetingsChange = { [weak self] meetings in self?.engine.setMeetings(meetings) }
        sync.onProblemChange = { [weak self] problem in self?.syncProblemChanged(problem) }
        account.onAccountChange = { [weak self] account in self?.accountChanged(account) }
        calendars.onChange = { [weak self] in self?.sync.requestRefresh(.calendarsChanged) }
        systemEvents = SystemEventMonitor { [weak self] event in self?.handle(event) }

        engine.setMeetings(sync.meetings)
        sync.isActive = account.isSignedIn
        sync.requestRefresh(.launch)
        sync.startPeriodicRefresh()
        refreshUI()

        if !account.isSignedIn { windows.open(.onboarding) }
    }

    private func refreshUI() {
        statusItem?.display = engine.display
        menuController?.model = menuModel()
    }

    func menuModel() -> StatusMenuModel {
        StatusMenuModel(
            meetings: engine.todayMeetings().map(StatusMenuModel.Meeting.init),
            notice: StatusMenuModel.notice(account: account.status, problem: sync.problem, lastSynced: sync.lastSynced),
            alarmsEnabled: engine.alarmSettings.alarmsEnabled,
            mutedForToday: engine.isMutedForToday,
            isPlaying: engine.isPlaying)
    }

    private func menuWillOpen() {
        sync.requestRefresh(.menuOpened)
        engine.evaluate()
        refreshUI()
    }

    private func handle(_ event: SystemEventMonitor.Event) {
        switch event {
        case .didWake:
            sync.requestRefresh(.wake)
        case .networkAvailable:
            sync.requestRefresh(.networkAvailable)
        case .dayChanged:
            sync.requestRefresh(.dayChanged)
        case .timeZoneChanged:
            NSTimeZone.resetSystemTimeZone()
            menuController?.timeZone = .current
            sync.requestRefresh(.timeZoneChanged)
        case .clockChanged:
            break
        }
        engine.evaluate()
        refreshUI()
    }

    private func syncProblemChanged(_ problem: SyncProblem?) {
        if problem == .signInRequired { account.reload() }
        refreshUI()
    }

    private func accountChanged(_ signedIn: AccountModel.SignedInAccount?) {
        calendars.reset()
        if let signedIn {
            if let previous = signedInEmail, previous != signedIn.email { forgetAccountData() }
            signedInEmail = signedIn.email
            sync.isActive = true
            sync.requestRefresh(.signedIn)
        } else {
            sync.isActive = false
            windows.open(.onboarding)
        }
        refreshUI()
    }

    private func forgetAccountData() {
        settings.watchedCalendarIDs = nil
        sync.clear()
    }

    func signOut() async {
        await account.signOut()
        guard !account.isSignedIn else { return }
        signedInEmail = nil
        forgetAccountData()
        refreshUI()
    }

    private func setVolume(_ volume: Float) {
        settings.volume = volume
        audio?.volume = settings.volume
    }

    private func makeWindow(_ kind: AppWindow) -> NSWindow {
        switch kind {
        case .onboarding:
            let flow = OnboardingFlow(
                account: account, calendars: calendars, settings: settings, finalBeatOffset: engine.finalBeatOffset,
                playTestAlarm: { [weak self] in self?.engine.startTestAlarm() },
                onFinish: { [weak self] in self?.windows.close(.onboarding) })
            return WindowCoordinator.makeWindow(for: kind, content: OnboardingView(flow: flow))
        case .settings:
            var actions = SettingsActions()
            actions.signIn = { [weak self] in Task { await self?.account.signIn() } }
            actions.signOut = { [weak self] in Task { await self?.signOut() } }
            actions.playTestAlarm = { [weak self] in self?.engine.startTestAlarm() }
            actions.showWelcome = { [weak self] in self?.windows.open(.onboarding) }
            actions.setVolume = { [weak self] volume in self?.setVolume(volume) }
            let view = SettingsView(account: account, calendars: calendars, loginItem: loginItem, settings: settings,
                                    actions: actions)
            return WindowCoordinator.makeWindow(for: kind, content: view)
        case .about:
            return WindowCoordinator.makeWindow(for: kind, content: AboutView())
        }
    }
}
