import Foundation

struct StatusItemDisplay: Equatable, Sendable {
    enum Flash: Equatable, Sendable {
        case none
        case slow
        case fast
    }

    enum Indicator: Equatable, Sendable {
        case normal
        case alarmsOff
        case mutedToday

        var isSuppressed: Bool { self != .normal }
    }

    var text: String?
    var flash: Flash
    var indicator: Indicator

    init(text: String? = nil, flash: Flash = .none, indicator: Indicator = .normal) {
        self.text = text
        self.flash = flash
        self.indicator = indicator
    }

    static let idle = StatusItemDisplay()

    func with(indicator: Indicator) -> StatusItemDisplay {
        var copy = self
        copy.indicator = indicator
        return copy
    }

    var accessibilityLabel: String {
        var parts = ["Broadcast"]
        if let text, !text.isEmpty { parts.append(text) }
        switch indicator {
        case .normal: break
        case .alarmsOff: parts.append("Alarms off")
        case .mutedToday: parts.append("Alarms muted for today")
        }
        return parts.joined(separator: ", ")
    }
}

extension StatusItemDisplay.Flash {
    var redToggleInterval: Duration? {
        switch self {
        case .none: nil
        case .slow: .milliseconds(500)
        case .fast: .milliseconds(200)
        }
    }
}

extension StatusItemDisplay {
    static func countdownText(title: String, remaining: TimeInterval) -> String {
        let total = max(0, Int(remaining.rounded(.up)))
        let minutes = total / 60
        let seconds = total % 60
        return "\(title) in \(minutes):\(String(format: "%02d", seconds))"
    }

    static func liveText(title: String) -> String {
        "\(title) is live!"
    }
}
