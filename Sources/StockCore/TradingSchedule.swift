import Foundation

/// Shanghai A-share continuous trading sessions; scheduler uses half-open intervals.
public enum TradingSchedule {
    /// Allow a delayed provider response to settle, without polling throughout rest time.
    public static let closingRefreshDuration: TimeInterval = 180
    private static var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    // Only years with a published exchange calendar can be scheduled.
    private static let holidayRanges: [Int: [(month: Int, days: ClosedRange<Int>)]] = [
        // https://www.sse.com.cn/disclosure/announcement/general/c/c_20251222_10802507.shtml
        2026: [(1, 1...3), (2, 15...23), (4, 4...6), (5, 1...5), (6, 19...21), (9, 25...27), (10, 1...7)],
        // https://www.sse.com.cn/disclosure/announcement/general/c/c_20261223_10841920.shtml
        2027: [(1, 1...3), (2, 5...13), (4, 3...5), (5, 1...5), (6, 9...9), (9, 15...15), (10, 1...7)]
    ]
    private static func holidays(for date: Date) -> [(month: Int, days: ClosedRange<Int>)]? {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return holidayRanges[calendar.component(.year, from: date)]
    }
    public static func isCalendarSupported(_ date: Date) -> Bool {
        holidays(for: date) != nil
    }
    public static func isTradingDay(_ date: Date) -> Bool {
        guard let ranges = holidays(for: date) else { return false }
        let parts = calendar.dateComponents([.weekday, .month, .day], from: date)
        guard let weekday = parts.weekday, (2...6).contains(weekday),
              let month = parts.month, let day = parts.day else { return false }
        return !ranges.contains { $0.month == month && $0.days.contains(day) }
    }
    private static func sessions(_ date: Date) -> [(Date, Date)] {
        guard isTradingDay(date) else { return [] }
        let day = calendar.startOfDay(for: date)
        return [(570, 690), (780, 900)].map { start, end in
            (day.addingTimeInterval(Double(start * 60)), day.addingTimeInterval(Double(end * 60)))
        }
    }
    public static func isOpen(_ date: Date) -> Bool {
        sessions(date).contains { date >= $0.0 && date < $0.1 }
    }
    public static func closingBoundary(at date: Date) -> Date? {
        sessions(date).map(\.1).first { date >= $0 && date < $0.addingTimeInterval(closingRefreshDuration) }
    }
    /// Closing boundaries always wake the app. Callers still missing the final quote
    /// can request bounded retries before pausing until the next open.
    public static func nextWake(after date: Date, interval: Int, awaitingClosingQuote: Bool = false) -> Date? {
        guard isCalendarSupported(date) else { return nil }
        let delay = Double(max(5, min(300, interval)))
        if awaitingClosingQuote, let close = closingBoundary(at: date) {
            // Even a five-minute user interval must retry before this short window ends.
            return min(date.addingTimeInterval(min(delay, 15)), close.addingTimeInterval(closingRefreshDuration))
        }
        for (start, end) in sessions(date) {
            if date < start { return start }
            if date < end { return min(date.addingTimeInterval(delay), end) }
        }
        for offset in 1...370 {
            guard let next = calendar.date(byAdding: .day, value: offset, to: date), isCalendarSupported(next) else { return nil }
            if let open = sessions(next).first?.0 { return open }
        }
        return nil
    }
}
