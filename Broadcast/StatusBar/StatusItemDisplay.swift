import Foundation

/// What the menu-bar status item should show. This is the only input to
/// `StatusItemController`; whatever drives alarms (the demo today, the
/// calendar scheduler later) just assigns a new value.
struct StatusItemDisplay: Equatable, Sendable {
    enum Flash: Equatable, Sendable {
        /// Normal menu-bar look, adapts to light and dark menu bars.
        case none
        /// Red background switches on and off about once a second.
        case slow
        /// Red background switches on and off clearly faster.
        case fast
    }

    /// Alarm state shown on the symbol itself.
    enum Indicator: Equatable, Sendable {
        /// Alarms are on.
        case normal
        /// The master switch is off: slashed symbol.
        case alarmsOff
        /// Muted for the rest of today: slashed symbol.
        case mutedToday

        var isSuppressed: Bool { self != .normal }
    }

    /// Text shown after the symbol. `nil` shows only the symbol.
    var text: String?
    var flash: Flash
    var indicator: Indicator

    init(text: String? = nil, flash: Flash = .none, indicator: Indicator = .normal) {
        self.text = text
        self.flash = flash
        self.indicator = indicator
    }

    /// Symbol only, no flashing.
    static let idle = StatusItemDisplay()

    /// The same display with another indicator.
    func with(indicator: Indicator) -> StatusItemDisplay {
        var copy = self
        copy.indicator = indicator
        return copy
    }

    /// VoiceOver label for the status item.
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
    /// Time the red background stays on (and then off) during one blink.
    /// `nil` when nothing blinks. Both rates stay under three flashes per
    /// second (the WCAG general flash threshold).
    var halfPeriod: Duration? {
        switch self {
        case .none: nil
        case .slow: .milliseconds(500)  // 1 flash per second
        case .fast: .milliseconds(200)  // 2.5 flashes per second
        }
    }
}

extension StatusItemDisplay {
    /// Formats a countdown such as "Standup in 0:16" or "Standup in 12:05".
    /// Rounds up, so the text reads "0:01" until the very moment of the start.
    /// Negative values are treated as zero.
    static func countdownText(title: String, remaining: TimeInterval) -> String {
        let total = max(0, Int(remaining.rounded(.up)))
        let minutes = total / 60
        let seconds = total % 60
        return "\(title) in \(minutes):\(String(format: "%02d", seconds))"
    }

    /// "Standup is live!"
    static func liveText(title: String) -> String {
        "\(title) is live!"
    }
}
