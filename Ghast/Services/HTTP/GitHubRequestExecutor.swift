import Foundation

/// Sends GitHub REST requests and is the one place their failures are classified: a 403 or
/// 429 is a rate limit when GitHub says when to come back (`Retry-After`, or
/// `X-RateLimit-Reset` once `X-RateLimit-Remaining` is 0; a 429 always is). A GET whose wait
/// is short is retried once after sleeping; anything else is thrown for the caller.
struct GitHubRequestExecutor: Sendable {
    /// The longest wait a request is held for before it is retried.
    static let maxRetryWait: TimeInterval = 60

    let transport: any HTTPTransport
    let clock: any AppClock
    let sleeper: Sleeper

    /// A 2xx (or one of `accepting`) reply's body and response. Cancellation passes through
    /// untouched so callers can tell it apart from a failure.
    func execute(
        _ request: URLRequest,
        accepting extraStatuses: Set<Int> = []
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        do {
            return try await attempt(request, accepting: extraStatuses)
        } catch let error as GitHubAPIError {
            guard let wait = retryWait(after: error, for: request) else { throw error }
            try await sleeper(.seconds(wait))
            return try await attempt(request, accepting: extraStatuses)
        }
    }

    private func attempt(
        _ request: URLRequest,
        accepting extraStatuses: Set<Int>
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            if error.isCancellation { throw error }
            throw GitHubAPIError.networkError(error)
        }
        guard (200..<300).contains(response.statusCode) || extraStatuses.contains(response.statusCode) else {
            throw Self.error(for: response, now: clock.now())
        }
        return (data, response)
    }

    /// Seconds to wait before the one retry; nil when the failure isn't a short rate limit on a GET.
    private func retryWait(after error: GitHubAPIError, for request: URLRequest) -> TimeInterval? {
        guard request.httpMethod == "GET", let resume = error.retryDate(now: clock.now()) else { return nil }
        let wait = max(0, resume.timeIntervalSince(clock.now()))
        return wait <= Self.maxRetryWait ? wait : nil
    }

    static func error(for response: HTTPURLResponse, now: Date) -> GitHubAPIError {
        let status = response.statusCode
        guard status == 403 || status == 429 else { return error(forStatus: status) }
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        let exhausted = response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
        let resetHeader = exhausted
            ? response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
            : nil
        guard status == 429 || retryAfter != nil || resetHeader != nil else { return error(forStatus: status) }
        // Retry-After is relative to this reply, so it becomes a date now; it wins over the header.
        let resetAt = retryAfter.map { now.addingTimeInterval($0) } ?? resetHeader
        return .rateLimited(status: status, retryAfter: retryAfter, resetAt: resetAt)
    }

    private static func error(forStatus status: Int) -> GitHubAPIError {
        switch status {
        case 401: .unauthorized
        case 404: .notFound
        case 500...599: .serverError(status)
        default: .httpStatus(status)
        }
    }
}
