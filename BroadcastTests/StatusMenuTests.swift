import AppKit
import BroadcastCore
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

    @Test func timesAreReformattedAfterATimeZoneChange() throws {
        let model = StatusMenuModel(meetings: [.init(id: "a", title: "Standup", start: date(9, 30))])
        let controller = StatusMenuController(model: model, actions: .init(), locale: locale, timeZone: timeZone)
        #expect(try #require(controller.menu.items.first { $0.title.hasSuffix("Standup") }).title.hasPrefix("9:30"))
        controller.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        #expect(try #require(controller.menu.items.first { $0.title.hasSuffix("Standup") }).title.hasPrefix("6:30"))
    }

    @Test func meetingSubmenuOffersJoinAndLiveRowsSaySo() throws {
        let link = URL(string: "https://meet.google.com/abc-defg-hij")!
        var joined: [URL] = []
        var actions = StatusMenuController.Actions()
        actions.joinMeeting = { joined.append($0) }
        let model = StatusMenuModel(meetings: [.init(id: "a", title: "Standup", start: date(9, 30), link: link,
                                                     isLive: true)])
        let controller = StatusMenuController(model: model, actions: actions, locale: locale, timeZone: timeZone)
        let row = try #require(controller.menu.items.first { $0.title.hasSuffix("Standup") })
        #expect(row.subtitle == Title.liveSubtitle)
        let join = try #require(row.submenu?.items.first)
        #expect(join.title == Title.joinMeeting)
        controller.joinMeeting(join)
        #expect(joined == [link])
    }

    @Test func signedOutAndNotConfiguredOfferSetUpInsteadOfAnEmptyList() throws {
        var setUps = 0
        var actions = StatusMenuController.Actions()
        actions.setUpCalendar = { setUps += 1 }
        let controller = StatusMenuController(model: StatusMenuModel(notice: .notConfigured), actions: actions,
                                              locale: locale, timeZone: timeZone)
        let setUp = try #require(controller.menu.items.first { $0.title == Title.setUpCalendar })
        #expect(setUp.subtitle == Title.setUpCalendarSubtitle)
        #expect(setUp.isEnabled)
        #expect(!titles(controller.menu).contains(Title.noMeetings))
        controller.setUpCalendar()
        #expect(setUps == 1)

        controller.model.notice = .signedOut
        #expect(titles(controller.menu).contains(Title.signIn))
    }

    @Test func syncProblemsAreOneQuietLine() throws {
        let controller = StatusMenuController(
            model: StatusMenuModel(notice: .offline(lastSynced: date(9, 41))), actions: .init(), locale: locale,
            timeZone: timeZone)
        let offline = try #require(controller.menu.items.first { $0.title == Title.offline })
        #expect(!offline.isEnabled)
        #expect(offline.subtitle?.hasPrefix("Showing meetings as of 9:41") == true)
        #expect(titles(controller.menu).contains(Title.noMeetings))

        controller.model.notice = .syncFailed("Google returned an error (HTTP 500).")
        let failed = try #require(controller.menu.items.first { $0.title == Title.syncFailed })
        #expect(failed.subtitle == "Google returned an error (HTTP 500).")
        #expect(!failed.isEnabled)
    }

    @Test func noticeMapping() {
        let synced = date(9, 0)
        #expect(StatusMenuModel.notice(account: .notConfigured, problem: nil, lastSynced: nil) == .notConfigured)
        #expect(StatusMenuModel.notice(account: .signedOut, problem: .offline, lastSynced: nil) == .signedOut)
        #expect(StatusMenuModel.notice(account: .signingIn, problem: nil, lastSynced: nil) == nil)
        #expect(StatusMenuModel.notice(account: .signedIn(email: nil), problem: nil, lastSynced: synced) == nil)
        #expect(StatusMenuModel.notice(account: .signedIn(email: nil), problem: .offline, lastSynced: synced)
            == .offline(lastSynced: synced))
        #expect(StatusMenuModel.notice(account: .signedIn(email: nil), problem: .signInRequired, lastSynced: nil)
            == .signedOut)
        #expect(StatusMenuModel.notice(account: .signedIn(email: nil), problem: .failed("x"), lastSynced: nil)
            == .syncFailed("x"))
    }

    @Test func rowsComeFromThePlannersTodayList() {
        let meeting = makeMeeting("a", "A very long meeting title that goes on and on", start: date(9, 30))
        let row = StatusMenuModel.Meeting(TodayMeeting(meeting: meeting, isSnoozed: true, isLive: false))
        #expect(row.isSnoozed)
        #expect(row.link == meeting.meetingLink)
        #expect(row.menuTitle(locale: locale, timeZone: timeZone).hasSuffix("…"))
    }
}
