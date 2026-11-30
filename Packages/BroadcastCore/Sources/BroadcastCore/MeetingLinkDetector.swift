import Foundation

public struct MeetingProvider: Sendable, Equatable {
    public let name: String
    public let hosts: [String]
    public let pathPrefixes: [String]
    public let excludedPathPrefixes: [String]

    private let rules: [PathRule]
    private let exclusions: [PathRule]

    public init(name: String, hosts: [String], pathPrefixes: [String] = [], excludedPathPrefixes: [String] = []) {
        self.name = name
        self.hosts = hosts.map { $0.lowercased() }
        let rules = pathPrefixes.map(PathRule.init)
        let exclusions = excludedPathPrefixes.map(PathRule.init)
        self.rules = rules
        self.exclusions = exclusions
        self.pathPrefixes = rules.map(\.normalized)
        self.excludedPathPrefixes = exclusions.map(\.normalized)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.hosts == rhs.hosts
            && lhs.pathPrefixes == rhs.pathPrefixes && lhs.excludedPathPrefixes == rhs.excludedPathPrefixes
    }

    public func matches(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host()?.lowercased() else { return false }
        guard hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
        let pathSegments = url.path().lowercased().split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let isBareDomain = pathSegments.isEmpty
        guard !isBareDomain else { return false }
        if exclusions.contains(where: { $0.matches(pathSegments) }) { return false }
        let servesOnlyMeetings = rules.isEmpty
        return servesOnlyMeetings || rules.contains { $0.matches(pathSegments) }
    }
}

private struct PathRule: Sendable, Equatable {
    enum Segment: Sendable, Equatable {
        case anySegment
        case digitsOnly
        case letterGroups([Int])
        case literal(String)

        static let anySegmentSymbol = "*"
        static let digitsOnlySymbol = "#"
        static let letterGroupsOpening: Character = "{"
        static let letterGroupsClosing: Character = "}"
        static let letterGroupSeparator: Character = "-"

        init(_ text: String) {
            switch text {
            case Self.anySegmentSymbol: self = .anySegment
            case Self.digitsOnlySymbol: self = .digitsOnly
            default: self = Self.letterGroups(in: text).map(Segment.letterGroups) ?? .literal(text)
            }
        }

        private static func letterGroups(in text: String) -> [Int]? {
            guard text.first == letterGroupsOpening, text.last == letterGroupsClosing, text.count > 2 else { return nil }
            let lengths = text.dropFirst().dropLast()
                .split(separator: letterGroupSeparator, omittingEmptySubsequences: false)
                .map { Int($0) }
            guard lengths.allSatisfy({ ($0 ?? 0) > 0 }) else { return nil }
            return lengths.compactMap { $0 }
        }

        var text: String {
            switch self {
            case .anySegment: Self.anySegmentSymbol
            case .digitsOnly: Self.digitsOnlySymbol
            case .letterGroups(let lengths):
                String(Self.letterGroupsOpening)
                    + lengths.map(String.init).joined(separator: String(Self.letterGroupSeparator))
                    + String(Self.letterGroupsClosing)
            case .literal(let text): text
            }
        }

        func matches(_ pathSegment: String) -> Bool {
            switch self {
            case .anySegment: true
            case .digitsOnly: !pathSegment.isEmpty && pathSegment.allSatisfy { $0.isASCII && $0.isNumber }
            case .letterGroups(let lengths):
                pathSegment.split(separator: Self.letterGroupSeparator, omittingEmptySubsequences: false)
                    .map { group in group.allSatisfy { $0.isASCII && $0.isLetter } ? group.count : -1 } == lengths
            case .literal(let text): text == pathSegment
            }
        }
    }

    let segments: [Segment]
    let requiresAnotherSegment: Bool

    init(_ raw: String) {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        segments = lower.split(separator: "/", omittingEmptySubsequences: true).map { Segment(String($0)) }
        requiresAnotherSegment = lower.hasSuffix("/") && !segments.isEmpty
    }

    var normalized: String {
        "/" + segments.map(\.text).joined(separator: "/") + (requiresAnotherSegment ? "/" : "")
    }

    func matches(_ pathSegments: [String]) -> Bool {
        let minimumCount = segments.count + (requiresAnotherSegment ? 1 : 0)
        guard pathSegments.count >= minimumCount else { return false }
        return zip(segments, pathSegments).allSatisfy { $0.matches($1) }
    }
}

public enum MeetingLinkDetector {
    public static let providers: [MeetingProvider] = [
        MeetingProvider(name: "Zoom", hosts: ["zoom.us", "zoom.com", "zoomgov.com"],
                        pathPrefixes: ["/j/", "/my/", "/s/", "/w/", "/wc/"]),
        MeetingProvider(name: "Google Meet", hosts: ["meet.google.com"],
                        pathPrefixes: ["/{3-4-3}", "/{10}", "/lookup/",
                                       "/u/#/{3-4-3}", "/u/#/{10}", "/u/#/lookup/"]),
        MeetingProvider(name: "Microsoft Teams", hosts: ["teams.microsoft.com", "teams.live.com", "teams.microsoft.us"],
                        pathPrefixes: ["/l/meetup-join/", "/meet/", "/v2/", "/dl/launcher/"]),
        MeetingProvider(name: "Webex", hosts: ["webex.com"],
                        pathPrefixes: ["/*/j.php", "/*/e.php", "/*/k2/j.php", "/meet/", "/join/", "/*/join/",
                                       "/wbxmjs/joinservice/", "/webappng/sites/*/meeting/"]),
        MeetingProvider(name: "Whereby", hosts: ["whereby.com"],
                        excludedPathPrefixes: ["/information", "/pricing", "/user", "/org", "/blog", "/login",
                                               "/signup", "/download", "/embedded", "/developers", "/legal",
                                               "/partners", "/templates", "/support", "/about", "/careers"]),
        MeetingProvider(name: "Around", hosts: ["around.co"], pathPrefixes: ["/r/"]),
        MeetingProvider(name: "Jitsi", hosts: ["meet.jit.si", "8x8.vc"]),
        MeetingProvider(name: "GoTo Meeting", hosts: ["gotomeeting.com"], pathPrefixes: ["/join/"]),
        MeetingProvider(name: "GoTo", hosts: ["gotomeet.me", "meet.goto.com"]),
        MeetingProvider(name: "GoTo App", hosts: ["app.goto.com"], pathPrefixes: ["/meeting/"]),
        MeetingProvider(name: "BlueJeans", hosts: ["bluejeans.com"], pathPrefixes: ["/#", "/s/"]),
        MeetingProvider(name: "Slack Huddle", hosts: ["app.slack.com", "slack.com"], pathPrefixes: ["/huddle/"]),
        MeetingProvider(name: "Amazon Chime", hosts: ["chime.aws"], pathPrefixes: ["/#"]),
        MeetingProvider(name: "RingCentral Meetings", hosts: ["meetings.ringcentral.com"], pathPrefixes: ["/j/"]),
        MeetingProvider(name: "RingCentral Video", hosts: ["v.ringcentral.com", "video.ringcentral.com"],
                        pathPrefixes: ["/join/"]),
        MeetingProvider(name: "Gather", hosts: ["app.gather.town"], pathPrefixes: ["/app/", "/invite"]),
        MeetingProvider(name: "Discord", hosts: ["discord.gg"]),
        MeetingProvider(name: "Pop", hosts: ["pop.com"], pathPrefixes: ["/j/"]),
        MeetingProvider(name: "Tuple", hosts: ["tuple.app"], pathPrefixes: ["/c/"]),
        MeetingProvider(name: "Livestorm", hosts: ["app.livestorm.co"], pathPrefixes: ["/p/"]),
    ]

    public static func hasMeetingLink(_ meeting: Meeting) -> Bool {
        meetingLink(for: meeting) != nil
    }

    public static func meetingLink(for meeting: Meeting) -> URL? {
        if let url = meeting.conferenceURL { return url }
        if let location = meeting.location, let url = providerURL(in: location) { return url }
        if let notes = meeting.notes, let url = providerURL(in: notes) { return url }
        return nil
    }

    public static func providerURL(in text: String) -> URL? {
        // NSDataDetector returns href values from HTML verbatim, without decoding entities such as &amp;.
        urls(in: decodeHTMLEntities(text)).first { provider(for: $0) != nil }
    }

    public static func provider(for url: URL) -> MeetingProvider? {
        providers.first { $0.matches(url) }
    }

    static func urls(in text: String) -> [URL] {
        guard !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, options: [], range: range).compactMap(\.url)
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
    ]

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            guard c == "&",
                  let semi = text[i...].prefix(12).firstIndex(of: ";") else {
                out.append(c); i = text.index(after: i); continue
            }
            let name = text[text.index(after: i)..<semi]
            var decoded: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
            } else if name.hasPrefix("#") {
                decoded = UInt32(name.dropFirst(), radix: 10).flatMap(Unicode.Scalar.init).map { String($0) }
            } else {
                decoded = namedEntities[name.lowercased()]
            }
            if let decoded {
                out += decoded
                i = text.index(after: semi)
            } else {
                out.append(c); i = text.index(after: i)
            }
        }
        return out
    }
}
