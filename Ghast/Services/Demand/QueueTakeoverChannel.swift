import Foundation

/// What one read of the take-over channel found.
enum TakeoverRead: Sendable, Equatable {
    /// The value hasn't changed since the ETag sent.
    case notModified
    /// The value (nil when there is no request) and the ETag to send next time.
    case value(String?, etag: String?)
}

/// Where a Mac asks the one holding a runner's job queue to let go, and where the holder looks
/// for that request. Shared by every Mac running a VM runner of the same name.
@MainActor
protocol QueueTakeoverChannel: AnyObject {
    /// Creates or overwrites the request.
    func write(_ value: String) async throws
    /// The current request, sent with `etag` when there is one.
    func read(etag: String?) async throws -> TakeoverRead
    /// Removes the request; already gone is fine.
    func delete() async throws
}

/// The channel as a GitHub Actions variable on the runner's repository or organization.
@MainActor
final class GitHubVariableTakeoverChannel: QueueTakeoverChannel {
    private let scope: RunnerScope
    private let name: String
    private let api: any GitHubAPIServiceProtocol

    init(scope: RunnerScope, name: String, api: any GitHubAPIServiceProtocol) {
        self.scope = scope
        self.name = name
        self.api = api
    }

    func write(_ value: String) async throws {
        try await api.setActionsVariable(scope: scope, name: name, value: value)
    }

    func read(etag: String?) async throws -> TakeoverRead {
        switch try await api.fetchActionsVariable(scope: scope, name: name, etag: etag) {
        case .notModified: .notModified
        case let .fresh(value, etag): .value(value, etag: etag)
        }
    }

    func delete() async throws {
        try await api.deleteActionsVariable(scope: scope, name: name)
    }
}
