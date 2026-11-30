import AppKit

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    struct Actions {
        var willOpen: @MainActor () -> Void = {}
        var stopSound: @MainActor () -> Void = {}
        var toggleSnooze: @MainActor (_ meetingID: String) -> Void = { _ in }
        var joinMeeting: @MainActor (URL) -> Void = { _ in }
        var setUpCalendar: @MainActor () -> Void = {}
        var setMutedForToday: @MainActor (Bool) -> Void = { _ in }
        var setAlarmsEnabled: @MainActor (Bool) -> Void = { _ in }
        var openSettings: @MainActor () -> Void = {}
        var quit: @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
        #if DEBUG
        var runDemoAlarm: @MainActor () -> Void = {}
        var showOnboarding: @MainActor () -> Void = {}
        #endif
    }

    enum Title {
        static let stopSound = "Stop Sound"
        static let today = "Today"
        static let noMeetings = "No More Online Meetings Today"
        static let snoozeAlarm = "Snooze Alarm"
        static let joinMeeting = "Join Meeting"
        static let snoozedSubtitle = "Alarm snoozed"
        static let liveSubtitle = "Live now"
        static let setUpCalendar = "Set Up Google Calendar…"
        static let setUpCalendarSubtitle = "See docs/google-oauth-setup.md"
        static let signIn = "Sign In to Google Calendar…"
        static let offline = "Offline"
        static let syncFailed = "Can’t Update Calendar"
        static let showingSavedMeetings = "Showing saved meetings"
        static func showingMeetings(asOf time: String) -> String { "Showing meetings as of \(time)" }
        static let muteToday = "Mute Alarms for the Rest of Today"
        static let turnAlarmsOff = "Turn Alarms Off"
        static let turnAlarmsOn = "Turn Alarms On"
        static let settings = "Settings…"
        static let quit = "Quit Broadcast"
        static let runDemo = "Run Demo Alarm"
        static let showOnboarding = "Show Onboarding"
    }

    let menu = NSMenu()
    private let actions: Actions
    private let locale: Locale

    var timeZone: TimeZone {
        didSet { if timeZone != oldValue { rebuild() } }
    }

    var model: StatusMenuModel {
        didSet { if model != oldValue { rebuild() } }
    }

    init(model: StatusMenuModel = StatusMenuModel(), actions: Actions,
         locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) {
        self.model = model
        self.actions = actions
        self.locale = locale
        self.timeZone = timeZone
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        rebuild()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        actions.willOpen()
    }

    private func rebuild() {
        menu.removeAllItems()

        if model.isPlaying {
            menu.addItem(item(Title.stopSound, #selector(stopSound)))
            menu.addItem(.separator())
        }

        menu.addItem(.sectionHeader(title: Title.today))
        if let notice = model.notice { menu.addItem(noticeItem(notice)) }
        if model.showsMeetings {
            if model.meetings.isEmpty {
                menu.addItem(disabled(Title.noMeetings))
            } else {
                for meeting in model.meetings { menu.addItem(meetingItem(meeting)) }
            }
        }

        menu.addItem(.separator())
        let mute = item(Title.muteToday, #selector(toggleMute))
        mute.state = model.mutedForToday ? .on : .off
        mute.isEnabled = model.alarmsEnabled
        menu.addItem(mute)
        menu.addItem(item(model.alarmsEnabled ? Title.turnAlarmsOff : Title.turnAlarmsOn, #selector(toggleAlarms)))

        #if DEBUG
        menu.addItem(.separator())
        menu.addItem(item(Title.runDemo, #selector(runDemoAlarm)))
        menu.addItem(item(Title.showOnboarding, #selector(showOnboarding)))
        #endif

        menu.addItem(.separator())
        menu.addItem(item(Title.settings, #selector(openSettings), key: ","))
        menu.addItem(item(Title.quit, #selector(quit), key: "q"))
    }

    private func disabled(_ title: String, subtitle: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.subtitle = subtitle
        item.isEnabled = false
        return item
    }

    private func noticeItem(_ notice: StatusMenuModel.Notice) -> NSMenuItem {
        switch notice {
        case .notConfigured:
            let row = item(Title.setUpCalendar, #selector(setUpCalendar))
            row.subtitle = Title.setUpCalendarSubtitle
            return row
        case .signedOut:
            return item(Title.signIn, #selector(setUpCalendar))
        case .offline(let lastSynced):
            let subtitle = lastSynced.map {
                Title.showingMeetings(asOf: StatusMenuModel.timeText($0, locale: locale, timeZone: timeZone))
            } ?? Title.showingSavedMeetings
            let row = disabled(Title.offline, subtitle: subtitle)
            row.image = NSImage(systemSymbolName: "wifi.slash", accessibilityDescription: Title.offline)
            return row
        case .syncFailed(let message):
            let row = disabled(Title.syncFailed, subtitle: message)
            row.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: Title.syncFailed)
            return row
        }
    }

    private func meetingItem(_ meeting: StatusMenuModel.Meeting) -> NSMenuItem {
        let row = NSMenuItem(title: meeting.menuTitle(locale: locale, timeZone: timeZone), action: nil, keyEquivalent: "")
        row.representedObject = meeting.id
        if meeting.isSnoozed {
            row.subtitle = Title.snoozedSubtitle
            row.image = NSImage(systemSymbolName: "bell.slash", accessibilityDescription: Title.snoozedSubtitle)
        } else if meeting.isLive {
            row.subtitle = Title.liveSubtitle
        }
        let submenu = NSMenu(title: meeting.title)
        submenu.autoenablesItems = false
        if let link = meeting.link {
            let join = item(Title.joinMeeting, #selector(joinMeeting(_:)))
            join.representedObject = link
            submenu.addItem(join)
        }
        let snooze = item(Title.snoozeAlarm, #selector(toggleSnooze(_:)))
        snooze.representedObject = meeting.id
        snooze.state = meeting.isSnoozed ? .on : .off
        snooze.isEnabled = model.alarmsEnabled && !model.mutedForToday
        submenu.addItem(snooze)
        row.submenu = submenu
        return row
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc func stopSound() { actions.stopSound() }
    @objc func toggleSnooze(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        actions.toggleSnooze(id)
    }
    @objc func joinMeeting(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? URL else { return }
        actions.joinMeeting(link)
    }
    @objc func setUpCalendar() { actions.setUpCalendar() }
    @objc func toggleMute() { actions.setMutedForToday(!model.mutedForToday) }
    @objc func toggleAlarms() { actions.setAlarmsEnabled(!model.alarmsEnabled) }
    @objc func openSettings() { actions.openSettings() }
    @objc func quit() { actions.quit() }
    #if DEBUG
    @objc func runDemoAlarm() { actions.runDemoAlarm() }
    @objc func showOnboarding() { actions.showOnboarding() }
    #endif
}
