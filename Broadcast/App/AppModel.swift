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
    private var ownershipWork: [UUID: Task<Void, Never>] = [:]
    private var unboundProvisionalOwner: String?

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
        sync.onSessionOutcome = { [weak self] problem in self?.sessionOutcome(problem) }
        sync.primaryCalendarID = { [weak self] in self?.account.email }
        account.onAccountChange = { [weak self] account in self?.accountChanged(account) }
        account.onAccountEmailLearned = { [weak self] email in self?.accountEmailLearned(email) }
        account.onSignInWillStart = { [weak self] in self?.sync.isSuspended = true }
        account.onSignInDidEnd = { [weak self] succeeded in self?.signInEnded(succeeded: succeeded) }
        calendars.onChange = { [weak self] in self?.sync.calendarSelectionChanged() }
        calendars.onSessionOutcome = { [weak self] problem in self?.sessionOutcome(problem) }

        engine.setMeetings(sync.meetings)
        if account.isSignedIn {
            adoptAccountData(email: account.email, moment: .launchWithStoredSession) { [weak self] _ in
                self?.resumeSync(.launch)
            }
        }
        onChange?()
        if !account.isSignedIn { onSignInNeeded?() }
    }

    func finishPendingOwnershipWork() async {
        while let task = ownershipWork.values.first {
            await task.value
        }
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

    private func sessionOutcome(_ problem: SyncProblem?) {
        switch problem {
        case .signInRequired: account.sessionWasRejected()
        case nil: account.sessionWasAccepted()
        case .offline, .failed: break
        }
        onChange?()
    }

    private func resumeSync(_ reason: CalendarSync.Reason) {
        sync.isActive = true
        sync.requestRefresh(reason)
    }

    private func accountChanged(_ signedIn: AccountModel.SignedInAccount?) {
        calendars.reset()
        if let signedIn {
            adoptAccountData(email: signedIn.email, moment: .newSignIn) { [weak self] _ in
                self?.resumeSync(.signedIn)
            }
        } else {
            sync.isActive = false
            onSignInNeeded?()
        }
        onChange?()
    }

    private func accountEmailLearned(_ email: String) {
        adoptAccountData(email: email, moment: .emailLearned) { [weak self] keptData in
            guard let self, !keptData else { return }
            calendars.reset()
            resumeSync(.signedIn)
        }
        onChange?()
    }

    private func adoptAccountData(email: String?, moment: AccountDataOwnership.Moment,
                                  then settled: @escaping @MainActor (_ keptData: Bool) -> Void) {
        let storedOwner = settings.accountDataOwner
        switch AccountDataOwnership.decide(storedOwner: storedOwner, email: email, moment: moment) {
        case .keep(let owner):
            adopt(owner)
            settled(true)
        case .startOver(let owner):
            forgetAccountData()
            adopt(owner)
            settled(false)
        case .promoteIfSameSession(_, let email) where storedOwner == unboundProvisionalOwner:
            settings.accountDataOwner = email
            settled(true)
        case .promoteIfSameSession(let provisionalSessionID, let email):
            track { [weak self] in
                guard let self else { return }
                let sameSession = await account.isCurrentSession(provisionalSessionID)
                guard settings.accountDataOwner == storedOwner, account.email == email else { return }
                if !sameSession { forgetAccountData() }
                settings.accountDataOwner = email
                settled(sameSession)
                onChange?()
            }
        }
    }

    private func adopt(_ owner: AccountDataOwnership.Owner) {
        switch owner {
        case .known(let owner):
            settings.accountDataOwner = owner
        case .newProvisional:
            bindToCurrentSession(AccountDataOwnership.unverifiedPrefix + UUID().uuidString)
        case .currentProvisional(let owner):
            bindToCurrentSession(owner)
        }
    }

    private func bindToCurrentSession(_ provisionalOwner: String) {
        settings.accountDataOwner = provisionalOwner
        unboundProvisionalOwner = provisionalOwner
        track { [weak self] in
            guard let self, let sessionID = await account.currentSessionID(),
                  settings.accountDataOwner == provisionalOwner, account.status == .signedIn(email: nil)
            else { return }
            settings.accountDataOwner = AccountDataOwnership.provisionalOwner(sessionID: sessionID)
        }
    }

    private func track(_ work: @escaping @MainActor () async -> Void) {
        let id = UUID()
        ownershipWork[id] = Task { [weak self] in
            await work()
            self?.ownershipWork[id] = nil
        }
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
        case emailLearned
    }

    enum Owner: Equatable {
        case known(String)
        case newProvisional
        case currentProvisional(String)
    }

    enum Decision: Equatable {
        case keep(Owner)
        case startOver(Owner)
        case promoteIfSameSession(provisionalSessionID: String, email: String)
    }

    static let unverifiedPrefix = "unverified:"

    static func provisionalOwner(sessionID: String) -> String {
        unverifiedPrefix + sessionID
    }

    static func provisionalSessionID(of owner: String?) -> String? {
        guard let owner, owner.hasPrefix(unverifiedPrefix) else { return nil }
        return String(owner.dropFirst(unverifiedPrefix.count))
    }

    static func decide(storedOwner: String?, email: String?, moment: Moment) -> Decision {
        let provisionalSessionID = provisionalSessionID(of: storedOwner)
        switch (moment, email) {
        case (.newSignIn, nil):
            return .startOver(.newProvisional)
        case (.newSignIn, let email?):
            return storedOwner == email ? .keep(.known(email)) : .startOver(.known(email))
        case (.launchWithStoredSession, nil), (.emailLearned, nil):
            if let storedOwner, provisionalSessionID != nil { return .keep(.currentProvisional(storedOwner)) }
            return storedOwner == nil ? .keep(.newProvisional) : .startOver(.newProvisional)
        case (.launchWithStoredSession, let email?), (.emailLearned, let email?):
            if let provisionalSessionID {
                return .promoteIfSameSession(provisionalSessionID: provisionalSessionID, email: email)
            }
            return storedOwner == nil || storedOwner == email ? .keep(.known(email)) : .startOver(.known(email))
        }
    }
}
