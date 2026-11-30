import Foundation
import GoogleCalendarKit
import Observation

@MainActor
@Observable
final class CalendarChoiceModel {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private(set) var loadState: LoadState = .idle
    private var available: [GoogleCalendar] = []

    @ObservationIgnored private let source: (any CalendarSource)?
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored var onChange: (@MainActor () -> Void)?

    init(source: (any CalendarSource)?, settings: SettingsStore) {
        self.source = source
        self.settings = settings
    }

    var watchedIDs: Set<String> {
        settings.watchedCalendarIDs ?? CalendarSelection.defaultIDs(in: available)
    }

    var calendars: [GoogleCalendar] {
        CalendarSelection.listed(available, keeping: watchedIDs)
    }

    var hasChoice: Bool { !watchedIDs.isEmpty }

    func isWatched(_ calendarID: String) -> Bool { watchedIDs.contains(calendarID) }

    func setWatched(_ watched: Bool, calendarID: String) {
        var ids = watchedIDs
        if watched { ids.insert(calendarID) } else { ids.remove(calendarID) }
        settings.watchedCalendarIDs = ids
        onChange?()
    }

    func confirmDefaultChoice() {
        guard settings.watchedCalendarIDs == nil, loadState == .loaded else { return }
        settings.watchedCalendarIDs = watchedIDs
        onChange?()
    }

    func load() async {
        guard let source, loadState != .loading else { return }
        loadState = .loading
        do {
            available = try await source.calendars()
            loadState = .loaded
        } catch {
            loadState = GoogleErrorText.shouldShow(error) ? .failed(GoogleErrorText.message(for: error)) : .idle
        }
    }

    func reset() {
        available = []
        loadState = .idle
    }
}
