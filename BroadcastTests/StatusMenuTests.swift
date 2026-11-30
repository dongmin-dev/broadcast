import AppKit
import Testing
@testable import Broadcast

@MainActor
@Suite("Status menu")
struct StatusMenuTests {
    typealias Title = StatusMenuController.Title

    let locale = Locale(identifier: "en_US")
    let timeZone = TimeZone(identifier: "UTC")!

    func date(_ hour: Int, _ minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: hour, minute: minute))!
    }

    func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }

    @Test func emptyStateAndStandardItems() {
        let controller = StatusMenuController(actions: .init(), locale: locale, timeZone: timeZone)
        let titles = titles(controller.menu)
        #expect(!titles.contains(Title.stopSound))
        #expect(titles.contains(Title.noMeetings))
        #expect(titles.contains(Title.muteToday))
        #expect(titles.contains(Title.turnAlarmsOff))
        #expect(titles.suffix(2) == [Title.settings, Title.quit])

        let settings = controller.menu.items.first { $0.title == Title.settings }
        #expect(settings?.keyEquivalent == "," && settings?.keyEquivalentModifierMask == .command)
        let quit = controller.menu.items.first { $0.title == Title.quit }
        #expect(quit?.keyEquivalent == "q")
        #expect(controller.menu.items.first { $0.title == Title.noMeetings }?.isEnabled == false)
    }

    @Test func stopSoundOnlyWhilePlaying() {
        var model = StatusMenuModel()
        model.isPlaying = true
        let controller = StatusMenuController(model: model, actions: .init(), locale: locale, timeZone: timeZone)
        #expect(controller.menu.items.first?.title == Title.stopSound)
        controller.model.isPlaying = false
        #expect(!titles(controller.menu).contains(Title.stopSound))
    }

    @Test func meetingRowsShowTimeAndTitleWithSnoozeSubmenu() throws {
        let model = StatusMenuModel(meetings: [
            .init(id: "a", title: "Standup", start: date(9, 30)),
            .init(id: "b", title: "Design Review", start: date(14, 0), isSnoozed: true),
        ])
        var toggled: [String] = []
        var actions = StatusMenuController.Actions()
        actions.toggleSnooze = { toggled.append($0) }
        let controller = StatusMenuController(model: model, actions: actions, locale: locale, timeZone: timeZone)

        let standup = try #require(controller.menu.items.first { $0.title.hasSuffix("Standup") })
        #expect(standup.title.hasPrefix("9:30"))
        #expect(standup.subtitle == nil)
        let snooze = try #require(standup.submenu?.items.first)
        #expect(snooze.title == Title.snoozeAlarm)
        #expect(snooze.state == .off)

        let review = try #require(controller.menu.items.first { $0.title.hasSuffix("Design Review") })
        #expect(review.subtitle == Title.snoozedSubtitle)
        #expect(review.image != nil)
        let unsnooze = try #require(review.submenu?.items.first)
        #expect(unsnooze.state == .on)

        controller.toggleSnooze(unsnooze)
        #expect(toggled == ["b"])
    }

    @Test func toggles() throws {
        var muted: [Bool] = []
        var enabled: [Bool] = []
        var actions = StatusMenuController.Actions()
        actions.setMutedForToday = { muted.append($0) }
        actions.setAlarmsEnabled = { enabled.append($0) }
        let controller = StatusMenuController(actions: actions, locale: locale, timeZone: timeZone)
        controller.toggleMute()
        controller.toggleAlarms()
        #expect(muted == [true])
        #expect(enabled == [false])

        controller.model.alarmsEnabled = false
        #expect(titles(controller.menu).contains(Title.turnAlarmsOn))
        let mute = try #require(controller.menu.items.first { $0.title == Title.muteToday })
        #expect(!mute.isEnabled)
    }

    @Test func storeAppliesSnoozeMuteAndMasterSwitch() throws {
        let suite = "BroadcastTests.menuStore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var now = date(9, 0)
        let store = MenuStateStore(defaults: defaults, calendar: calendar, now: { now })
        var published: [StatusMenuModel] = []
        store.onChange = { published.append($0) }

        store.setMeetings([
            .init(id: "late", title: "Planning", start: date(15, 0)),
            .init(id: "early", title: "Standup", start: date(9, 30)),
            .init(id: "past", title: "Breakfast", start: date(8, 0)),
        ])
        #expect(store.model.meetings.map(\.id) == ["early", "late"])
        #expect(store.model.indicator == .normal)

        store.toggleSnooze(meetingID: "late")
        #expect(store.model.meetings.last?.isSnoozed == true)
        store.toggleSnooze(meetingID: "late")
        #expect(store.model.meetings.last?.isSnoozed == false)

        store.mutedForToday = true
        #expect(store.model.indicator == .mutedToday)
        now = date(23, 59)
        #expect(store.mutedForToday)
        let firstMinutesOfNextDay = date(23, 59).addingTimeInterval(120)
        now = firstMinutesOfNextDay
        #expect(!store.mutedForToday)
        #expect(store.model.meetings.isEmpty)

        store.alarmsEnabled = false
        #expect(store.model.indicator == .alarmsOff)
        #expect(published.count >= 5)
    }

    @Test func stubMeetingsStayWithinToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        #expect(StubMeetings.rest(ofDayAfter: date(9, 0), calendar: calendar).count == 3)
        #expect(StubMeetings.rest(ofDayAfter: date(23, 50), calendar: calendar).isEmpty)
    }
}
