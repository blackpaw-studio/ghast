import Foundation
@testable import Ghast

/// A take-over channel the test scripts: records writes, reads (with the ETag sent) and
/// deletes. Reads answer from `reads` in order, then repeat `steadyRead`.
@MainActor
final class FakeTakeoverChannel: QueueTakeoverChannel {
    private(set) var writes: [String] = []
    private(set) var readETags: [String?] = []
    private(set) var deleteCount = 0
    /// Thrown by the next write, then cleared.
    var writeError: Error?
    /// Thrown by every delete while set.
    var deleteError: Error?
    /// Answers to the next reads, in order; an error is thrown.
    var reads: [Result<TakeoverRead, Error>] = []
    var steadyRead = TakeoverRead.value(nil, etag: nil)
    /// Runs on each read, before it answers (to move a clock, say).
    var onRead: (@MainActor () -> Void)?

    var readCount: Int { readETags.count }

    func write(_ value: String) async throws {
        if let error = writeError { writeError = nil; throw error }
        writes.append(value)
    }

    func read(etag: String?) async throws -> TakeoverRead {
        readETags.append(etag)
        onRead?()
        guard !reads.isEmpty else { return steadyRead }
        return try reads.removeFirst().get()
    }

    func delete() async throws {
        deleteCount += 1
        if let deleteError { throw deleteError }
    }

    /// The requests written, decoded.
    var requests: [QueueTakeoverRequest] { writes.compactMap(QueueTakeoverRequest.parse) }
}
