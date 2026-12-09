import Foundation

package protocol IntradayProviding {
    func fetch(_ symbol: StockSymbol, mode: IntradayMode) async throws -> IntradaySeries
}

package enum IntradayServiceError: LocalizedError {
    case response, oversized
    package var errorDescription: String? {
        switch self {
        case .response: return "走势服务暂时不可用，请检查网络后重试。"
        case .oversized: return "走势数据超出支持范围，请稍后重试。"
        }
    }
}

package struct IntradayService: IntradayProviding {
    private let fetchData: (URLRequest) async throws -> (Data, URLResponse)
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()
    package init() { fetchData = { try await Self.session.data(for: $0) } }
    package init(fetchData: @escaping (URLRequest) async throws -> (Data, URLResponse)) {
        self.fetchData = fetchData
    }

    package func fetch(_ symbol: StockSymbol, mode: IntradayMode) async throws -> IntradaySeries {
        var url: URLComponents
        switch mode {
        case .line:
            url = URLComponents(string: "https://web.ifzq.gtimg.cn/appstock/app/minute/query")!
            url.queryItems = [URLQueryItem(name: "code", value: symbol.rawValue)]
        case .fiveMinute:
            url = URLComponents(string: "https://ifzq.gtimg.cn/appstock/app/kline/mkline")!
            // Enough to include the entire current session even when opened late.
            // The parser selects the quote's date, never a rolling mix of days.
            url.queryItems = [URLQueryItem(name: "param", value: symbol.rawValue + ",m5,,96")]
        }
        var request = URLRequest(url: url.url!)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await fetchData(request)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw IntradayServiceError.response }
        guard data.count <= 512_000 else { throw IntradayServiceError.oversized }
        switch mode {
        case .line: return try IntradayParser.minutes(data, symbol: symbol)
        case .fiveMinute: return try IntradayParser.candles(data, symbol: symbol)
        }
    }
}
