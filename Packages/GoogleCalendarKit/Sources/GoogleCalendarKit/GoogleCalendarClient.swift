import Foundation
import os

public struct RetryPolicy: Sendable, Hashable {
    public var maxRetries: Int
    public var baseDelay: Duration
    public var maxDelay: Duration

    public init(maxRetries: Int = 3, baseDelay: Duration = .milliseconds(500), maxDelay: Duration = .seconds(16)) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    public static let `default` = RetryPolicy()
    public static let none = RetryPolicy(maxRetries: 0)
}

public struct GoogleCalendarClient: Sendable {
    private let tokens: any AccessTokenProvider
    private let transport: any HTTPTransport
    private let retryPolicy: RetryPolicy
    private let allDayTimeZone: TimeZone
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let pageSize: Int
    private static let logger = Logger(subsystem: "GoogleCalendarKit", category: "GoogleCalendarClient")
    static let maxPages = 100
    static let maxNewerTokenRetries = 2

    public init(
        auth: any AccessTokenProvider,
        transport: any HTTPTransport = URLSessionTransport(),
        retryPolicy: RetryPolicy = .default,
        allDayTimeZone: TimeZone = .current
    ) {
        self.init(auth: auth, transport: transport, retryPolicy: retryPolicy, allDayTimeZone: allDayTimeZone,
                  pageSize: 250, sleep: { try await Task.sleep(for: $0) }, now: { Date() })
    }

    init(
        auth: any AccessTokenProvider,
        transport: any HTTPTransport,
        retryPolicy: RetryPolicy,
        allDayTimeZone: TimeZone,
        pageSize: Int,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.tokens = auth
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.allDayTimeZone = allDayTimeZone
        self.pageSize = pageSize
        self.sleep = sleep
    }

    public func calendars() async throws -> [GoogleCalendar] {
        try await withSession { session in try await calendars(session: session) }
    }

    private func calendars(session: String) async throws -> [GoogleCalendar] {
        var result: [GoogleCalendar] = []
        var pageToken: String?
        for _ in 0..<Self.maxPages {
            var query = [("maxResults", "250"), ("showHidden", "true")]
            if let pageToken { query.append(("pageToken", pageToken)) }
            let page: CalendarListPage = try await get(session: session, path: ["users", "me", "calendarList"], query: query)
            result += (page.items ?? []).filter { $0.deleted != true }.map(GoogleCalendar.init)
            pageToken = page.nextPageToken
            if pageToken == nil { return result }
        }
        throw GoogleCalendarError.tooManyResults
    }

    public func events(
        calendarIDs: some Sequence<String>,
        from start: Date,
        to end: Date,
        includeCancelled: Bool = false
    ) async throws -> [GoogleCalendarEvent] {
        guard start < end else { return [] }
        let ids = Array(Set(calendarIDs)).sorted()
        guard !ids.isEmpty else { return [] }
        let perCalendar = try await withSession { session in
            try await withThrowingTaskGroup(of: [GoogleCalendarEvent].self) { group in
                for id in ids {
                    group.addTask {
                        try await events(session: session, calendarID: id, from: start, to: end, includeCancelled: includeCancelled)
                    }
                }
                var all: [GoogleCalendarEvent] = []
                for try await events in group { all += events }
                return all
            }
        }
        return perCalendar.sorted {
            ($0.start, $0.end, $0.calendarID, $0.id) < ($1.start, $1.end, $1.calendarID, $1.id)
        }
    }

    // Google filters all-day events at midnight in each calendar's own time zone.
    static let allDayQueryPadding: TimeInterval = 26 * 3600

    func events(session: String, calendarID: String, from start: Date, to end: Date, includeCancelled: Bool) async throws -> [GoogleCalendarEvent] {
        var result: [GoogleCalendarEvent] = []
        var pageToken: String?
        var complete = false
        for _ in 0..<Self.maxPages {
            var query = [
                ("singleEvents", "true"),
                ("orderBy", "startTime"),
                ("timeMin", RFC3339.string(from: start.addingTimeInterval(-Self.allDayQueryPadding))),
                ("timeMax", RFC3339.string(from: end.addingTimeInterval(Self.allDayQueryPadding))),
                ("maxResults", String(pageSize)),
            ]
            if includeCancelled { query.append(("showDeleted", "true")) }
            if let pageToken { query.append(("pageToken", pageToken)) }
            let page: EventsPage = try await get(session: session, path: ["calendars", calendarID, "events"], query: query)
            let calendarTimeZone = page.timeZone.flatMap(TimeZone.init(identifier:))
            result += (page.items ?? []).compactMap {
                EventMapping.event(from: $0, calendarID: calendarID, allDayTimeZone: allDayTimeZone, calendarTimeZone: calendarTimeZone)
            }
            pageToken = page.nextPageToken
            if pageToken == nil { complete = true; break }
        }
        guard complete else { throw GoogleCalendarError.tooManyResults }
        return result.filter { event in
            (includeCancelled || !event.isCancelled) && Self.overlaps(event, from: start, to: end)
        }
    }

    static func overlaps(_ event: GoogleCalendarEvent, from start: Date, to end: Date) -> Bool {
        guard event.start < end else { return false }
        return event.end > start || (event.end <= event.start && event.start >= start)
    }

    static func url(path: [String], query: [(String, String)]) -> URL {
        let base = GoogleEndpoints.calendarAPI.absoluteString
        let encodedPath = path.map(FormEncoding.escape).joined(separator: "/")
        let queryString = query.isEmpty ? "" : "?" + FormEncoding.encode(query)
        return URL(string: "\(base)/\(encodedPath)\(queryString)")!
    }

    private func withSession<T: Sendable>(_ body: (String) async throws -> T) async throws -> T {
        let session = try await tokens.accessToken(forceRefresh: false, session: nil).sessionID
        let result = try await body(session)
        guard await tokens.isCurrentSession(session) else { throw GoogleCalendarError.sessionChanged }
        return result
    }

    private func get<T: Decodable>(session: String, path: [String], query: [(String, String)]) async throws -> T {
        let url = Self.url(path: path, query: query)
        let data = try await authorizedData(for: url, session: session)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GoogleCalendarError.invalidResponse("\(T.self): \(error)")
        }
    }

    private func authorizedData(for url: URL, session: String) async throws -> Data {
        var refreshedAfter401 = false
        var newerTokenRetries = 0
        var retries = 0
        var token = try await tokens.accessToken(forceRefresh: false, session: session).value
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await transport.send(request)
            let status = response.statusCode
            if (200..<300).contains(status) { return data }

            let apiError = APIErrorBody.decode(data)
            let isRateLimit = status == 429 || (status == 403 && apiError.isRateLimit)
            if isRateLimit || [500, 502, 503, 504].contains(status) {
                let retryAfter = response.retryAfter(now: now())
                if retries < retryPolicy.maxRetries, let delay = delay(forRetry: retries, retryAfter: retryAfter) {
                    retries += 1
                    Self.logger.info("HTTP \(status) from Calendar API; retry \(retries) after \(delay)")
                    try await sleep(delay)
                    token = try await tokens.accessToken(forceRefresh: false, session: session).value
                    continue
                }
                if isRateLimit { throw GoogleCalendarError.rateLimited(retryAfter: retryAfter) }
                throw GoogleCalendarError.http(status: status, message: apiError.message)
            }
            switch status {
            case 401:
                let current = try await tokens.accessToken(forceRefresh: false, session: session).value
                if current != token, newerTokenRetries < Self.maxNewerTokenRetries {
                    newerTokenRetries += 1
                    token = current
                    continue
                }
                if refreshedAfter401 { throw GoogleCalendarError.unauthorized }
                refreshedAfter401 = true
                token = try await tokens.accessToken(forceRefresh: true, session: session).value
                continue
            case 403:
                throw GoogleCalendarError.forbidden(reason: apiError.reason, message: apiError.message)
            case 404:
                throw GoogleCalendarError.notFound(message: apiError.message)
            default:
                throw GoogleCalendarError.http(status: status, message: apiError.message)
            }
        }
    }

    private func delay(forRetry attempt: Int, retryAfter: TimeInterval?) -> Duration? {
        if let retryAfter {
            let components = retryPolicy.maxDelay.components
            let maxSeconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
            guard retryAfter <= maxSeconds else { return nil }
            return .milliseconds(Int64((retryAfter * 1000).rounded()))
        }
        let exponential = retryPolicy.baseDelay * (1 << min(attempt, 16))
        return min(exponential, retryPolicy.maxDelay)
    }
}

struct APIErrorBody: Decodable {
    struct Inner: Decodable {
        struct Item: Decodable { let reason: String? }
        let message: String?
        let errors: [Item]?
        let status: String?
    }

    let error: Inner?

    static func decode(_ data: Data) -> APIErrorBody {
        (try? JSONDecoder().decode(APIErrorBody.self, from: data)) ?? APIErrorBody(error: nil)
    }

    var reason: String? { error?.errors?.first?.reason }
    var message: String? { error?.message }

    var isRateLimit: Bool {
        guard let reason else { return error?.status == "RESOURCE_EXHAUSTED" }
        return ["rateLimitExceeded", "userRateLimitExceeded", "quotaExceeded"].contains(reason)
    }
}
