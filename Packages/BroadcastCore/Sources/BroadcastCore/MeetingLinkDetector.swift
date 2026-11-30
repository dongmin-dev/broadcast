import Foundation

/// An online meeting provider recognised in free text (location / notes).
///
/// Path rules are written as paths, e.g. `/j/`, `/*/j.php`, `/#`, and compared segment by
/// segment, case-insensitively:
/// - a segment `*` matches any one segment, `#` matches one all-digit segment, any other
///   segment must be equal;
/// - a rule ending in `/` additionally requires at least one more segment after it
///   (`/j/` matches `/j/123` but not `/j/`);
/// - the URL path may have more segments than the rule (rules are prefixes).
public struct MeetingProvider: Sendable, Equatable {
    public let name: String
    /// Hosts that belong to the provider. A URL matches when its host equals one of these
    /// or is a subdomain of it (`company.zoom.us` matches `zoom.us`). Stored lowercased.
    public let hosts: [String]
    /// If non-empty, the URL path must match one of these (the provider's join routes), so a
    /// link to a marketing page is not mistaken for a meeting. If empty, any non-root path
    /// matches (for hosts that only serve meetings). Stored normalised (lowercased, leading `/`).
    public let pathPrefixes: [String]
    /// Paths that never match even if `pathPrefixes` allows them. Same syntax, normalised.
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
        let segments = url.path().lowercased().split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        // A bare domain is never a meeting room.
        guard !segments.isEmpty else { return false }
        if exclusions.contains(where: { $0.matches(segments) }) { return false }
        return rules.isEmpty || rules.contains { $0.matches(segments) }
    }
}

/// One normalised path rule (see `MeetingProvider`).
private struct PathRule: Sendable, Equatable {
    let segments: [String]
    let requiresMore: Bool

    init(_ raw: String) {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespaces)
        segments = lower.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        requiresMore = lower.hasSuffix("/")
    }

    var normalized: String {
        "/" + segments.joined(separator: "/") + (requiresMore && !segments.isEmpty ? "/" : "")
    }

    func matches(_ path: [String]) -> Bool {
        guard path.count >= segments.count + (requiresMore ? 1 : 0) else { return false }
        for (rule, seg) in zip(segments, path) {
            switch rule {
            case "*": continue
            case "#": if seg.isEmpty || !seg.allSatisfy(\.isASCII) || !seg.allSatisfy(\.isNumber) { return false }
            default: if rule != seg { return false }
            }
        }
        return true
    }
}

/// Decides whether a meeting has an online meeting link and exposes that link.
public enum MeetingLinkDetector {
    /// The single list of known providers. Add new providers here. Providers whose hosts also
    /// serve marketing pages are restricted to their join routes.
    public static let providers: [MeetingProvider] = [
        MeetingProvider(name: "Zoom", hosts: ["zoom.us", "zoom.com", "zoomgov.com"],
                        pathPrefixes: ["/j/", "/my/", "/s/", "/w/", "/wc/"]),
        MeetingProvider(name: "Google Meet", hosts: ["meet.google.com"]),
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

    /// Whether the meeting has an online meeting link.
    public static func hasMeetingLink(_ meeting: Meeting) -> Bool {
        meetingLink(for: meeting) != nil
    }

    /// The meeting link: `conferenceURL` if set, else the first known-provider URL in
    /// `location`, else in `notes`.
    public static func meetingLink(for meeting: Meeting) -> URL? {
        if let url = meeting.conferenceURL { return url }
        if let location = meeting.location, let url = providerURL(in: location) { return url }
        if let notes = meeting.notes, let url = providerURL(in: notes) { return url }
        return nil
    }

    /// The first URL in `text` that belongs to a known provider. HTML character references
    /// (`&amp;`, `&#38;`, `&#x26;`, …) are decoded first, so links from HTML notes keep
    /// their query parameters intact.
    public static func providerURL(in text: String) -> URL? {
        urls(in: decodeHTMLEntities(text)).first { provider(for: $0) != nil }
    }

    /// The known provider a URL belongs to, if any.
    public static func provider(for url: URL) -> MeetingProvider? {
        providers.first { $0.matches(url) }
    }

    /// All web links found in `text`, in order of appearance.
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

    /// Decodes HTML character references (named ones relevant to links, and numeric ones).
    /// Unknown references are left as they are.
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
