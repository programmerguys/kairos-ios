import Foundation

/// Real ChatGPT account usage quota parsed from `https://chatgpt.com/backend-api/wham/usage`.
public struct ChatGPTUsageQuota: Equatable, Sendable, Codable {
    /// Remaining percentage (0...100) for the 7-day weekly window (`secondary_window`),
    /// falling back to `primary_window` if the plan only exposes a single window.
    public let weeklyRemainingPercent: Int
    public let weeklyResetAt: Date?
    /// Optional 5-hour rolling window (`primary_window`) remaining percentage (0...100).
    public let shortWindowRemainingPercent: Int?
    public let shortWindowResetAt: Date?
    public let planType: String?
    public let fetchedAt: Date

    public init(
        weeklyRemainingPercent: Int,
        weeklyResetAt: Date? = nil,
        shortWindowRemainingPercent: Int? = nil,
        shortWindowResetAt: Date? = nil,
        planType: String? = nil,
        fetchedAt: Date = Date()
    ) {
        self.weeklyRemainingPercent = min(100, max(0, weeklyRemainingPercent))
        self.weeklyResetAt = weeklyResetAt
        self.shortWindowRemainingPercent = shortWindowRemainingPercent.map { min(100, max(0, $0)) }
        self.shortWindowResetAt = shortWindowResetAt
        self.planType = planType
        self.fetchedAt = fetchedAt
    }

    public var progress: Double {
        Double(weeklyRemainingPercent) / 100.0
    }

    public var isLow: Bool {
        weeklyRemainingPercent < 20
    }

    /// Formats reset time concisely in Chinese (e.g. "周日 08:00 重置").
    public func formattedResetLabel(
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> String? {
        guard let reset = weeklyResetAt else { return nil }
        var cal = calendar
        cal.timeZone = timeZone

        let hm = DateFormatter()
        hm.calendar = cal
        hm.timeZone = timeZone
        hm.locale = Locale(identifier: "zh_CN")
        hm.dateFormat = "HH:mm"
        let timeText = hm.string(from: reset)

        if cal.isDate(reset, inSameDayAs: now) {
            return "今日 \(timeText) 重置"
        }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
           cal.isDate(reset, inSameDayAs: tomorrow) {
            return "明日 \(timeText) 重置"
        }
        let weekdayNames = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weekday = cal.component(.weekday, from: reset)
        if reset.timeIntervalSince(now) < 7 * 86_400, weekday >= 1, weekday < weekdayNames.count {
            return "\(weekdayNames[weekday]) \(timeText) 重置"
        }
        let md = DateFormatter()
        md.calendar = cal
        md.timeZone = timeZone
        md.locale = Locale(identifier: "zh_CN")
        md.dateFormat = "M/d HH:mm"
        return "\(md.string(from: reset)) 重置"
    }

    /// Defensively parses `backend-api/wham/usage` JSON payloads.
    public static func parse(from data: Data, now: Date = Date()) -> ChatGPTUsageQuota? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let planType = root["plan_type"] as? String
        let rateLimit = (root["rate_limit"] as? [String: Any])
            ?? (root["codex_rate_limit"] as? [String: Any])
            ?? root

        let primary = parseWindow(rateLimit["primary_window"] as? [String: Any], now: now)
        let secondary = parseWindow(rateLimit["secondary_window"] as? [String: Any], now: now)

        // Prefer 7-day weekly window (`secondary_window`); fall back to `primary_window` if absent.
        guard let weekly = secondary ?? primary else {
            return nil
        }

        return ChatGPTUsageQuota(
            weeklyRemainingPercent: weekly.remainingPercent,
            weeklyResetAt: weekly.resetAt,
            shortWindowRemainingPercent: secondary != nil ? primary?.remainingPercent : nil,
            shortWindowResetAt: secondary != nil ? primary?.resetAt : nil,
            planType: planType,
            fetchedAt: now
        )
    }

    private struct WindowParsed {
        let remainingPercent: Int
        let resetAt: Date?
    }

    private static func parseWindow(_ dict: [String: Any]?, now: Date) -> WindowParsed? {
        guard let dict else { return nil }
        let remaining: Int
        if let rem = numericDouble(dict["remaining_percent"]) {
            remaining = Int(rem.rounded())
        } else if let used = numericDouble(dict["used_percent"]) {
            remaining = Int((100.0 - used).rounded())
        } else {
            return nil
        }

        let resetAt: Date?
        if let epoch = numericDouble(dict["reset_at"]), epoch > 1_000_000_000 {
            resetAt = Date(timeIntervalSince1970: epoch)
        } else if let iso = dict["reset_at"] as? String, let parsed = parseISO8601(iso) {
            resetAt = parsed
        } else if let after = numericDouble(dict["reset_after_seconds"]), after >= 0 {
            resetAt = now.addingTimeInterval(after)
        } else {
            resetAt = nil
        }

        return WindowParsed(remainingPercent: min(100, max(0, remaining)), resetAt: resetAt)
    }

    private static func numericDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: string) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: string)
    }
}
