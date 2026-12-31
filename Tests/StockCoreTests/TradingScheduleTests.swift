import Foundation
import Testing
import StockCore

private func moment(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

@Test func refreshCalendarStopsOnHolidayWeekendAndSessionClose() {
    for text in ["2026-01-01T02:00:00Z", "2026-02-23T02:00:00Z", "2026-04-06T02:00:00Z", "2026-05-05T02:00:00Z", "2026-06-19T02:00:00Z", "2026-09-25T02:00:00Z", "2026-10-07T02:00:00Z", "2026-10-10T02:00:00Z", "2026-10-23T03:30:00Z", "2026-10-23T07:00:00Z"] {
        #expect(!TradingSchedule.isOpen(moment(text)))
    }
    #expect(TradingSchedule.isOpen(moment("2026-10-08T01:30:00Z")))
    #expect(TradingSchedule.isOpen(moment("2026-10-23T05:00:00Z")))
    #expect(!MarketClock.isTradingTime(moment("2026-10-07T02:00:00Z")))
}

@Test func nextRefreshHonorsIntervalAndResumesAtOpen() {
    for (input, interval, expected) in [
        ("2026-10-23T02:00:00Z", 37, "2026-10-23T02:00:37Z"),
        ("2026-10-23T03:29:50Z", 60, "2026-10-23T03:30:00Z"),
        ("2026-10-23T03:30:00Z", 15, "2026-10-23T05:00:00Z"),
        ("2026-10-23T07:00:00Z", 15, "2026-10-26T01:30:00Z"),
        ("2026-09-30T07:00:00Z", 15, "2026-10-08T01:30:00Z"),
        ("2026-10-26T01:29:59Z", 15, "2026-10-26T01:30:00Z"),
        ("2026-12-31T07:00:00Z", 15, "2027-01-04T01:30:00Z")
    ] {
        #expect(TradingSchedule.nextWake(after: moment(input), interval: interval) == moment(expected))
    }
}

@Test func holidaysAndMakeupWeekendsResumeAtNextShanghaiOpenIn2027() {
    for (closed, reopens) in [
        ("01-01", "01-04"), ("01-31", "02-01"), ("02-05", "02-15"), ("02-14", "02-15"),
        ("04-03", "04-06"), ("05-01", "05-06"), ("05-08", "05-10"), ("06-09", "06-10"),
        ("09-15", "09-16"), ("09-26", "09-27"), ("10-01", "10-08"), ("10-09", "10-11")
    ] {
        let holiday = moment("2027-\(closed)T02:00:00Z")
        let open = moment("2027-\(reopens)T01:30:00Z")
        #expect(!TradingSchedule.isTradingDay(holiday))
        #expect(TradingSchedule.nextWake(after: holiday, interval: 15) == open)
        #expect(TradingSchedule.isOpen(open))
    }
}

@Test func calendarCoverageEndsAtShanghaiNewYear() {
    let lastClose = moment("2027-12-31T07:00:00Z")
    #expect(TradingSchedule.closingBoundary(at: lastClose) == lastClose)
    #expect(TradingSchedule.nextWake(after: lastClose, interval: 15) == nil)
    #expect(TradingSchedule.isCalendarSupported(moment("2027-12-31T15:59:59Z")))
    #expect(!TradingSchedule.isCalendarSupported(moment("2027-12-31T16:00:00Z")))
    let unsupported = moment("2028-01-04T02:00:00Z")
    #expect(!TradingSchedule.isTradingDay(unsupported))
    #expect(TradingSchedule.nextWake(after: unsupported, interval: 15) == nil)
}

@Test(arguments: ["2026-10-23T03:30:00Z", "2026-10-23T07:00:00Z"])
func closingRefreshWindowToleratesTimerDelayAndHasFixedDeadline(timestamp: String) {
    let close = moment(timestamp)
    #expect(TradingSchedule.closingBoundary(at: close.addingTimeInterval(-0.001)) == nil)
    #expect(TradingSchedule.closingBoundary(at: close) == close)
    #expect(TradingSchedule.closingBoundary(at: close.addingTimeInterval(179.999)) == close)
    #expect(TradingSchedule.closingBoundary(at: close.addingTimeInterval(180)) == nil)
    #expect(TradingSchedule.nextWake(after: close, interval: 15, awaitingClosingQuote: true) == close.addingTimeInterval(15))
    #expect(TradingSchedule.nextWake(after: close, interval: 300, awaitingClosingQuote: true) == close.addingTimeInterval(15))
    #expect(TradingSchedule.nextWake(after: close.addingTimeInterval(179), interval: 300, awaitingClosingQuote: true) == close.addingTimeInterval(180))
    #expect(TradingSchedule.nextWake(after: close.addingTimeInterval(180), interval: 15, awaitingClosingQuote: true)
        == TradingSchedule.nextWake(after: close.addingTimeInterval(180), interval: 15))
    #expect(!TradingSchedule.isOpen(close) && !TradingSchedule.isOpen(close.addingTimeInterval(15)))
}

@Test func closingRefreshDoesNotPollHolidaysWeekendsOrUnsupportedCalendars() {
    for text in ["2026-10-01T03:30:00Z", "2026-10-24T07:00:00Z", "2027-06-09T07:00:00Z", "2028-01-04T07:00:00Z", "2026-10-23T04:00:00Z"] {
        let now = moment(text)
        #expect(TradingSchedule.closingBoundary(at: now) == nil)
        #expect(TradingSchedule.nextWake(after: now, interval: 15, awaitingClosingQuote: true)
            == TradingSchedule.nextWake(after: now, interval: 15))
    }
}

@Test func refreshIntervalMigratesAndRejectsInvalidPersistedValues() throws {
    let encoded = try JSONEncoder().encode(SavedState())
    var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    json.removeValue(forKey: "refreshIntervalSeconds")
    #expect(try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: json)).refreshIntervalSeconds == 15)
    for seconds in [0, 4, 301, -1] {
        json["refreshIntervalSeconds"] = seconds
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: json)) }
    }
    var state = SavedState(); state.refreshIntervalSeconds = 37
    #expect(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state)) == state)
}
