import Foundation
import StockCore

// The terminal reads only display fields. The desktop app owns state and quote-cache writes.
private struct Row: Encodable {
    let symbol, alias, name, timestamp, price, change, percent, previous, high, low: String
    let points: [[String]]

    init(symbol: StockSymbol, alias: String, name: String, quote: Quote?, series: IntradaySeries? = nil) {
        self.symbol = symbol.rawValue
        self.alias = alias
        self.name = name
        func number(_ value: Decimal?, digits: Int, signed: Bool = false) -> String {
            guard let value else { return "—" }
            let format = signed ? "%+.\(digits)f" : "%.\(digits)f"
            return String(format: format, NSDecimalNumber(decimal: value).doubleValue)
        }
        let digits = symbol.priceFractionDigits
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TradingMinute.calendar.timeZone
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss"
        timestamp = quote.map { clock.string(from: $0.timestamp) } ?? ""
        price = number(quote?.last, digits: digits)
        percent = quote.map { number($0.percent, digits: 2, signed: true) + "%" } ?? "—"
        change = number(quote?.change, digits: digits, signed: true)
        previous = number(quote?.previousClose, digits: digits)
        high = number(quote?.dayHigh, digits: digits)
        low = number(quote?.dayLow, digits: digits)
        clock.dateFormat = "HHmm"
        points = (series?.points ?? []).map { [clock.string(from: $0.timestamp), number($0.price, digits: digits)] }
    }
}

private struct Snapshot: Encodable {
    let rows: [Row]
    let market: String
    let nextRefresh: TimeInterval?
    let warning: String?
}

private func snapshot(at directory: URL, codes: ArraySlice<String>) async throws -> Snapshot {
    let state: SavedState
    if codes.isEmpty {
        state = try StateFile(url: directory.appendingPathComponent("state.json")).load()
    } else {
        var seen = Set<StockSymbol>()
        let items = try codes.compactMap { code -> WatchItem? in
            let symbol = try StockSymbol(code)
            guard seen.insert(symbol).inserted else { return nil }
            return WatchItem(symbol: symbol, name: symbol.code)
        }
        state = SavedState(items: items)
    }

    var quotes: [String: Quote] = [:]
    var warning: String?
    do {
        quotes = try await QuoteService().fetch(state.items.map(\.symbol))
        let missing = state.items.count - quotes.count
        if missing > 0 { warning = "有 \(missing) 项未收到有效报价" }
    } catch {
        warning = "行情请求失败 · " + error.localizedDescription
    }
    let now = Date()
    let interval = state.refreshIntervalSeconds
    let market: String
    if !TradingSchedule.isCalendarSupported(now) { market = "日历待更新" }
    else if TradingSchedule.isOpen(now) {
        market = "交易中 · \(interval) 秒"
        if warning == nil && quotes.values.contains(where: { !MarketClock.isFresh($0, now: now) }) {
            warning = "行情源报价延迟，请查看报价时间"
        }
    } else { market = "休市" }

    let needsClose = TradingSchedule.closingBoundary(at: now).map { close in
        state.items.contains { item in quotes[item.id].map { $0.timestamp < close } ?? true }
    } ?? false
    var next = TradingSchedule.nextWake(after: now, interval: interval, awaitingClosingQuote: needsClose)
    if !state.items.isEmpty && quotes.isEmpty {
        // Recover an initially offline terminal even when it was opened after the close.
        let retry = now.addingTimeInterval(Double(min(interval, 60)))
        next = min(next ?? retry, retry)
    }
    let rows = state.items.map { item in
        let quote = quotes[item.id]
        return Row(symbol: item.symbol, alias: state.aliases[item.id] ?? item.symbol.code,
                   name: quote?.name ?? item.name, quote: quote)
    }
    return Snapshot(rows: rows, market: market, nextRefresh: next?.timeIntervalSince1970, warning: warning)
}

private func historyRow(_ series: IntradaySeries, alias: String = "—") throws -> Row {
    guard let quote = series.quote else { throw IntradayHistoryError.unavailable }
    return Row(symbol: series.symbol, alias: alias, name: quote.name, quote: quote, series: series)
}

@main private enum TerminalData {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count >= 2 else { throw IntradayHistoryError.format }
            let rows: [Row]
            switch args[0] {
            case "snapshot":
                let data = try await snapshot(at: URL(fileURLWithPath: args[1], isDirectory: true), codes: args.dropFirst(2))
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(data))
                return
            case "history":
                let symbol = try StockSymbol(args[1])
                rows = [try await historyRow(IntradayService().fetch(symbol, mode: .line))]
            case "demo":
                let fixtures = URL(fileURLWithPath: args[1], isDirectory: true)
                rows = try [("stock", "sh600519", "GZMT"), ("etf", "sz159915", "CYBETFYF")].map { kind, id, alias in
                    let url = fixtures.appendingPathComponent("intraday-20261113-\(kind)-minute.json")
                    let series = try IntradayParser.minutes(Data(contentsOf: url), symbol: StockSymbol(id))
                    return try historyRow(series, alias: alias)
                }
            default: throw IntradayHistoryError.format
            }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(rows))
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
