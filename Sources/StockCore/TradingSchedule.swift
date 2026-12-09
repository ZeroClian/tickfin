import Foundation

/// Shanghai A-share continuous trading sessions; scheduler uses half-open intervals.
/// Calendar source: https://www.sse.com.cn/disclosure/announcement/general/c/c_20251222_10802507.shtml
public enum TradingSchedule {
    /// Allow a delayed provider response to settle, without polling throughout rest time.
    public static let closingRefreshDuration: TimeInterval = 180
    private static var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    private static let holidays2026: Set<String> = {
        let ranges: [(Int, ClosedRange<Int>)] = [(1, 1...3), (2, 15...23), (4, 4...6), (5, 1...5), (6, 19...21), (9, 25...27), (10, 1...7)]
        return Set(ranges.flatMap { month, days in days.map { String(format: "2026-%02d-%02d", month, $0) } })
    }()
    public static func isCalendarSupported(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite && calendar.component(.year, from: date) == 2026
    }
    public static func isTradingDay(_ date: Date) -> Bool {
        guard isCalendarSupported(date) else { return false }
        return (2...6).contains(calendar.component(.weekday, from: date)) && !holidays2026.contains(MarketClock.day(date))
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
