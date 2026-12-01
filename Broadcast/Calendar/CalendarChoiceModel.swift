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
    @ObservationIgnored var onSessionOutcome: (@MainActor (SyncProblem?) -> Void)?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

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
        if let loading {
            await loading.value
            return
        }
        guard let source else { return }
        let generation = self.generation
        if available.isEmpty { loadState = .loading }
        let task = Task { [weak self] in
            let result: Result<[GoogleCalendar], any Error>
            do {
                result = .success(try await source.calendars())
            } catch {
                result = .failure(error)
            }
            self?.finishLoading(result, generation: generation)
        }
        loading = task
        await task.value
    }

    private func finishLoading(_ result: Result<[GoogleCalendar], any Error>, generation: Int) {
        guard generation == self.generation else { return }
        loading = nil
        switch result {
        case .success(let calendars):
            available = calendars
            loadState = .loaded
            onSessionOutcome?(nil)
        case .failure(let error):
            loadState = available.isEmpty ? .failed(GoogleErrorText.message(for: error)) : .loaded
            if GoogleErrorText.shouldShow(error) { onSessionOutcome?(SyncProblem(error)) }
        }
    }

    func reset() {
        generation += 1
        loading?.cancel()
        loading = nil
        available = []
        loadState = .idle
    }
}
