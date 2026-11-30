import BroadcastCore
import Foundation

@MainActor
final class AppModel {
    let settings: SettingsStore
    let account: AccountModel
    let calendars: CalendarChoiceModel
    let sync: CalendarSync
    let engine: AlarmEngine
    private let audio: (any AlarmAudio)?

    var onChange: (@MainActor () -> Void)?
    var onSignInNeeded: (@MainActor () -> Void)?

    init(
        settings: SettingsStore,
        session: (any GoogleAccountSession)?,
        source: (any CalendarSource)?,
        audio: (any AlarmAudio)?,
        timer: any AlarmTimer = TaskAlarmTimer(),
        now: @escaping @MainActor () -> Date = { Date.now },
        calendar: @escaping @MainActor () -> Calendar = { Calendar.autoupdatingCurrent },
        monotonicNow: @escaping @MainActor () -> TimeInterval = { CalendarSync.monotonicSeconds() }
    ) {
        self.settings = settings
        self.audio = audio
        audio?.volume = settings.volume
        account = AccountModel(session: session)
        calendars = CalendarChoiceModel(source: source, settings: settings)
        sync = CalendarSync(source: source, settings: settings, now: now, calendar: calendar,
                            monotonicNow: monotonicNow)
        engine = AlarmEngine(audio: audio, settings: settings, timer: timer, now: now, calendar: calendar)
    }

    func start() {
        engine.onChange = { [weak self] in self?.onChange?() }
        sync.onMeetingsChange = { [weak self] meetings in self?.meetingsChanged(meetings) }
        sync.onProblemChange = { [weak self] problem in self?.syncProblemChanged(problem) }
        sync.primaryCalendarID = { [weak self] in self?.account.email }
        account.onAccountChange = { [weak self] account in self?.accountChanged(account) }
        calendars.onChange = { [weak self] in self?.sync.calendarSelectionChanged() }

        if account.isSignedIn { adoptAccountData(email: account.email, claimingUnownedData: true) }
        engine.setMeetings(sync.meetings)
        sync.isActive = account.isSignedIn
        sync.requestRefresh(.launch)
        onChange?()
        if !account.isSignedIn { onSignInNeeded?() }
    }

    func menuModel() -> StatusMenuModel {
        StatusMenuModel(
            meetings: engine.todayMeetings().map(StatusMenuModel.Meeting.init),
            notice: StatusMenuModel.notice(account: account.status, problem: sync.problem, lastSynced: sync.lastSynced),
            alarmsEnabled: engine.alarmSettings.alarmsEnabled,
            mutedForToday: engine.isMutedForToday,
            isPlaying: engine.isPlaying)
    }

    func menuWillOpen() {
        sync.requestRefresh(.menuOpened)
        engine.evaluate()
        onChange?()
    }

    func handle(_ event: SystemEventMonitor.Event) {
        switch event {
        case .didWake: sync.requestRefresh(.wake)
        case .networkAvailable: sync.requestRefresh(.networkAvailable)
        case .dayChanged: sync.requestRefresh(.dayChanged)
        case .timeZoneChanged: sync.requestRefresh(.timeZoneChanged)
        case .clockChanged: sync.requestRefresh(.clockChanged)
        }
        engine.evaluate()
        onChange?()
    }

    func signOut() async {
        await account.signOut()
        guard !account.isSignedIn else { return }
        forgetAccountData()
        settings.accountDataOwner = nil
        onChange?()
    }

    func setVolume(_ volume: Float) {
        settings.volume = volume
        audio?.volume = settings.volume
    }

    private func meetingsChanged(_ meetings: [Meeting]) {
        engine.setMeetings(meetings)
        onChange?()
    }

    private func syncProblemChanged(_ problem: SyncProblem?) {
        switch problem {
        case .signInRequired: account.sessionWasRejected()
        case nil: account.sessionWasAccepted()
        case .offline, .failed: break
        }
        onChange?()
    }

    private func accountChanged(_ signedIn: AccountModel.SignedInAccount?) {
        calendars.reset()
        if let signedIn {
            adoptAccountData(email: signedIn.email, claimingUnownedData: false)
            sync.isActive = true
            sync.requestRefresh(.signedIn)
        } else {
            sync.isActive = false
            onSignInNeeded?()
        }
        onChange?()
    }

    private func adoptAccountData(email: String?, claimingUnownedData: Bool) {
        let owner = email ?? ""
        let current = settings.accountDataOwner
        let keep = current == owner || (current == nil && claimingUnownedData)
        if !keep { forgetAccountData() }
        settings.accountDataOwner = owner
    }

    private func forgetAccountData() {
        settings.watchedCalendarIDs = nil
        sync.clear()
    }
}
