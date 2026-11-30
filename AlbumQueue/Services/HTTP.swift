import Foundation

protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AppError.invalidResponse }
        return (data, response)
    }
}

actor RateLimit {
    private var waiting = false
    private var until: Date?

    func check() throws {
        guard !waiting else { throw AppError.rateLimited(until) }
    }

    func allowManualRetry() {
        guard until.map({ $0 <= Date() }) ?? true else { return }
        waiting = false
        until = nil
    }

    func limited(seconds: TimeInterval?) -> AppError {
        waiting = true
        if let seconds {
            let deadline = Date().addingTimeInterval(seconds)
            if until.map({ $0 < deadline }) ?? true { until = deadline }
        }
        return .rateLimited(until)
    }
}

func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
    guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
    if let seconds = Double(value), seconds.isFinite { return max(0, seconds) }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
}
