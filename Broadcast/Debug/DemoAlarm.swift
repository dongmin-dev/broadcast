#if DEBUG
import Foundation

extension AlarmEngine {
    static let demoTitle = "Standup"
    static let demoCountdown: TimeInterval = 20

    func runDemoAlarm() {
        startTestAlarm(title: Self.demoTitle, countdown: Self.demoCountdown)
    }
}
#endif
