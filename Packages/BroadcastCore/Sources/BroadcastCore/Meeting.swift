import Foundation

public struct Meeting: Sendable, Identifiable, Equatable, Hashable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var isCancelled: Bool
    public var isDeclinedBySelf: Bool
    public var conferenceURL: URL?
    public var location: String?
    public var notes: String?

    public init(
        id: String,
        title: String,
        start: Date,
        end: Date,
        isAllDay: Bool = false,
        isCancelled: Bool = false,
        isDeclinedBySelf: Bool = false,
        conferenceURL: URL? = nil,
        location: String? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.isCancelled = isCancelled
        self.isDeclinedBySelf = isDeclinedBySelf
        self.conferenceURL = conferenceURL
        self.location = location
        self.notes = notes
    }
}

extension Meeting {
    public var meetingLink: URL? { MeetingLinkDetector.meetingLink(for: self) }

    public var isQualifying: Bool {
        !isAllDay && !isCancelled && !isDeclinedBySelf && meetingLink != nil
    }

    public func isInProgress(at date: Date) -> Bool {
        start <= date && date < end
    }

    public var presentationEnd: Date {
        max(end, start.addingTimeInterval(AlarmPlanner.liveDuration))
    }
}
