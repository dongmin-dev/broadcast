import GoogleCalendarKit
import SwiftUI

struct CalendarChoiceRows: View {
    let model: CalendarChoiceModel

    var body: some View {
        if case .failed(let message) = model.loadState {
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { Task { await model.load() } }
            }
        } else if model.loadState != .loaded {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading Calendars…").foregroundStyle(.secondary)
            }
        } else if model.calendars.isEmpty {
            Text("No Calendars").foregroundStyle(.secondary)
        } else {
            ForEach(model.calendars) { calendar in
                Toggle(isOn: Binding(
                    get: { model.isWatched(calendar.id) },
                    set: { model.setWatched($0, calendarID: calendar.id) }
                )) {
                    CalendarLabel(calendar: calendar)
                }
            }
        }
    }
}

private struct CalendarLabel: View {
    let calendar: GoogleCalendar

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(Color(hex: calendar.colorHex) ?? .accentColor)
                .accessibilityHidden(true)
            Text(calendar.name)
            if calendar.isPrimary {
                Text("Primary").foregroundStyle(.secondary)
            }
        }
    }
}

extension Color {
    init?(hex: String?) {
        guard var digits = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
