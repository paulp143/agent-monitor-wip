import AgentMonitorCore
import Foundation

/// German texts of the usage view (S8). The CLI's raw values are shown as they are when they are not known.
enum UsageText {
    /// The window name in the footer and the popover.
    static func windowName(_ key: String) -> String {
        switch key {
        case "five_hour": "5 Std."
        case "seven_day": "7 Tage"
        default: key
        }
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "allowed": "Normal"
        case "allowed_warning", "warning": "Warnung"
        case "rejected", "limit_reached": "Limit erreicht"
        default: "Status: \(raw)"
        }
    }

    /// „42 %“ from a fraction (0.42), rounded.
    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded())) %"
    }

    /// „Zurückgesetzt um 14:30“.
    static func resetTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateFormat = "HH:mm"
        return "Zurückgesetzt um \(formatter.string(from: date))"
    }

    /// „Stand: vor 4 Min.“, relative to `now`.
    static func age(of date: Date, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.unitsStyle = .abbreviated
        return "Stand: \(formatter.localizedString(for: date, relativeTo: now))"
    }

    /// The footer line: „5 Std.: 42 % · 7 Tage: 13 %“, from the two known windows that are present.
    static func summary(_ usage: UsageState?) -> String {
        guard let usage else { return "Nutzung: noch keine Daten" }
        let parts = ["five_hour", "seven_day"].compactMap { key -> String? in
            guard let window = usage.status.windows.first(where: { $0.key == key }),
                  let utilization = window.utilization else { return nil }
            return "\(windowName(key)): \(percent(utilization))"
        }
        return parts.isEmpty ? "Nutzung: \(status(usage.status.status))" : parts.joined(separator: " · ")
    }
}
