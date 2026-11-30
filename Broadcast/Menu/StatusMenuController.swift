import AppKit

/// Builds the menu shown when the status item is clicked from a
/// `StatusMenuModel`.
///
/// Structure (macOS HIG, menus and menu bar extras):
///
///     Stop Sound                         (only while playing)
///     ─────
///     Today                              (section header)
///     9:30 AM  Standup               ▸   Snooze Alarm ✓
///     ─────
///     Mute Alarms for the Rest of Today  ✓
///     Turn Alarms Off / Turn Alarms On
///     ─────
///     Run Demo Alarm, Show Onboarding    (Debug builds only)
///     ─────
///     Settings…                          ⌘,
///     Quit Broadcast                     ⌘Q
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    struct Actions {
        /// Called when the menu is about to open, to refresh the model.
        var willOpen: @MainActor () -> Void = {}
        var stopSound: @MainActor () -> Void = {}
        var toggleSnooze: @MainActor (_ meetingID: String) -> Void = { _ in }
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
        static let snoozedSubtitle = "Alarm snoozed"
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
    private let timeZone: TimeZone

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
        if model.meetings.isEmpty {
            let empty = NSMenuItem(title: Title.noMeetings, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for meeting in model.meetings { menu.addItem(meetingItem(meeting)) }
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

    private func meetingItem(_ meeting: StatusMenuModel.Meeting) -> NSMenuItem {
        let row = NSMenuItem(title: meeting.menuTitle(locale: locale, timeZone: timeZone), action: nil, keyEquivalent: "")
        row.representedObject = meeting.id
        if meeting.isSnoozed {
            row.subtitle = Title.snoozedSubtitle
            row.image = NSImage(systemSymbolName: "bell.slash", accessibilityDescription: Title.snoozedSubtitle)
        }
        let submenu = NSMenu(title: meeting.title)
        submenu.autoenablesItems = false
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

    // MARK: Actions (internal so tests can trigger them)

    @objc func stopSound() { actions.stopSound() }
    @objc func toggleSnooze(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        actions.toggleSnooze(id)
    }
    @objc func toggleMute() { actions.setMutedForToday(!model.mutedForToday) }
    @objc func toggleAlarms() { actions.setAlarmsEnabled(!model.alarmsEnabled) }
    @objc func openSettings() { actions.openSettings() }
    @objc func quit() { actions.quit() }
    #if DEBUG
    @objc func runDemoAlarm() { actions.runDemoAlarm() }
    @objc func showOnboarding() { actions.showOnboarding() }
    #endif
}
