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
        sync.onProblemChange = { [weak self] _ in self?.onChange?() }
        sync.onSessionOutcome = { [weak self] problem in self?.sessionOutcome(problem, from: .eventSync) }
        sync.primaryCalendarID = { [weak self] in self?.account.email }
        account.onAccountChange = { [weak self] account in self?.accountChanged(account) }
        account.onSignInWillStart = { [weak self] in self?.sync.isSuspended = true }
        account.onSignInDidEnd = { [weak self] succeeded in self?.signInEnded(succeeded: succeeded) }
        calendars.onChange = { [weak self] in self?.sync.calendarSelectionChanged() }
        calendars.onSessionOutcome = { [weak self] problem in self?.sessionOutcome(problem, from: .calendarList) }

        if account.isSignedIn { adoptAccountData(for: account.identity) }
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
        let kept = currentAccountData
        sync.isActive = false
        forgetAccountData()
        settings.accountDataOwner = nil
        onChange?()
        await account.signOut()
        if account.isSignedIn {
            restore(kept)
            sync.isActive = true
            sync.requestRefresh(.signedIn)
        }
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

    private func signInEnded(succeeded: Bool) {
        if succeeded { sync.forgetProblem() }
        sync.isSuspended = false
        sync.requestRefresh(.signedIn)
    }

    private func sessionOutcome(_ problem: SyncProblem?, from check: AccountModel.SessionCheck) {
        switch problem {
        case .signInRequired: account.sessionWasRejected(by: check)
        case nil: account.sessionWasAccepted(by: check)
        case .offline, .failed: break
        }
        onChange?()
    }

    private func accountChanged(_ signedIn: AccountModel.SignedInAccount?) {
        guard let signedIn else {
            calendars.reset()
            sync.isActive = false
            onSignInNeeded?()
            onChange?()
            return
        }
        let previousSession = settings.accountDataOwner?.sessionID
        adoptAccountData(for: signedIn.identity)
        guard settings.accountDataOwner?.sessionID != previousSession || !sync.isActive else { return }
        calendars.reset()
        sync.isActive = true
        sync.requestRefresh(.signedIn)
        onChange?()
    }

    private func adoptAccountData(for credential: CredentialIdentity?) {
        switch AccountDataOwnership.decide(owner: settings.accountDataOwner, credential: credential) {
        case .keep(let owner):
            settings.accountDataOwner = owner
        case .startOver(let owner):
            forgetAccountData()
            settings.accountDataOwner = owner
        }
    }

    private struct AccountData {
        var owner: CredentialIdentity?
        var watchedCalendarIDs: Set<String>?
        var snoozedMeetingIDs: Set<Meeting.ID>
        var plannerState: AlarmPlannerState
        var calendarCache: CalendarSync.Snapshot
    }

    private var currentAccountData: AccountData {
        AccountData(owner: settings.accountDataOwner, watchedCalendarIDs: settings.watchedCalendarIDs,
                    snoozedMeetingIDs: settings.alarmSettings.snoozedMeetingIDs, plannerState: settings.plannerState,
                    calendarCache: sync.snapshot)
    }

    private func restore(_ data: AccountData) {
        settings.accountDataOwner = data.owner
        settings.watchedCalendarIDs = data.watchedCalendarIDs
        settings.alarmSettings.snoozedMeetingIDs = data.snoozedMeetingIDs
        settings.plannerState = data.plannerState
        sync.restore(data.calendarCache)
    }

    private func forgetAccountData() {
        settings.watchedCalendarIDs = nil
        settings.alarmSettings.snoozedMeetingIDs = []
        settings.plannerState = AlarmPlannerState()
        sync.clear()
    }
}

enum AccountDataOwnership {
    enum Decision: Equatable {
        case keep(CredentialIdentity)
        case startOver(CredentialIdentity?)
    }

    static func decide(owner: CredentialIdentity?, credential: CredentialIdentity?) -> Decision {
        guard let credential else { return .startOver(nil) }
        guard let owner else { return .startOver(credential) }
        if owner.sessionID == credential.sessionID {
            var updated = credential
            updated.accountID = credential.accountID ?? owner.accountID
            return .keep(updated)
        }
        return owner.isProvablySameAccount(as: credential) ? .keep(credential) : .startOver(credential)
    }
}
