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
        account.onSignInWillStart = { [weak self] in self?.sync.isSuspended = true }
        account.onSignInDidEnd = { [weak self] succeeded in self?.signInEnded(succeeded: succeeded) }
        calendars.onChange = { [weak self] in self?.sync.calendarSelectionChanged() }

        if account.isSignedIn { adoptAccountData(email: account.email, moment: .launchWithStoredSession) }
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
            adoptAccountData(email: signedIn.email, moment: .newSignIn)
            sync.isActive = true
            sync.requestRefresh(.signedIn)
        } else {
            sync.isActive = false
            onSignInNeeded?()
        }
        onChange?()
    }

    private func adoptAccountData(email: String?, moment: AccountDataOwnership.Moment) {
        let decision = AccountDataOwnership.decide(storedOwner: settings.accountDataOwner, email: email, moment: moment)
        if !decision.keepsData { forgetAccountData() }
        settings.accountDataOwner = decision.owner
    }

    private struct AccountData {
        var owner: String?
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
    enum Moment {
        case launchWithStoredSession
        case newSignIn
    }

    struct Decision: Equatable {
        var keepsData: Bool
        var owner: String
    }

    static let unverifiedPrefix = "unverified:"

    static func decide(storedOwner: String?, email: String?,
                       moment: Moment, makeToken: () -> String = { UUID().uuidString }) -> Decision {
        switch (moment, email) {
        case (.newSignIn, nil):
            return Decision(keepsData: false, owner: unverifiedPrefix + makeToken())
        case (.newSignIn, let email?):
            return Decision(keepsData: storedOwner == email, owner: email)
        case (.launchWithStoredSession, nil):
            guard let storedOwner, storedOwner.hasPrefix(unverifiedPrefix) else {
                return Decision(keepsData: storedOwner == nil, owner: unverifiedPrefix + makeToken())
            }
            return Decision(keepsData: true, owner: storedOwner)
        case (.launchWithStoredSession, let email?):
            return Decision(keepsData: storedOwner == nil || storedOwner == email, owner: email)
        }
    }
}
