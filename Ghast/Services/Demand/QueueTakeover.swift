import CryptoKit
import Foundation

/// The GitHub Actions variable that carries a take-over request for one runner's job queue.
enum QueueTakeoverVariable {
    static let prefix = "GHAST_QUEUE_"
    /// Longest name Ghast writes. GitHub documents no maximum, so this stays conservative.
    static let maxLength = 64
    /// `_` plus this many hex characters of the full runner name's SHA-256 end a clipped name.
    private static let hashLength = 8

    /// `GHAST_QUEUE_<RUNNER>`: the runner name uppercased, every character outside
    /// `[A-Z0-9_]` turned into `_`. A name past `maxLength` is clipped and gets a short hash
    /// of the full runner name, so two long names never share a variable.
    static func name(for runnerName: String) -> String {
        let sanitised = String(runnerName.uppercased().map { isAllowed($0) ? $0 : "_" })
        let full = prefix + sanitised
        guard full.count > maxLength else { return full }
        let digest = SHA256.hash(data: Data(runnerName.utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined().prefix(hashLength).uppercased()
        return String(full.prefix(maxLength - hashLength - 1)) + "_" + hash
    }

    private static func isAllowed(_ character: Character) -> Bool {
        guard character.isASCII, let scalar = character.unicodeScalars.first else { return false }
        switch scalar {
        case "A"..."Z", "0"..."9", "_": return true
        default: return false
        }
    }
}

/// A take-over request: the variable's JSON value. Everything in it is untrusted.
struct QueueTakeoverRequest: Codable, Equatable, Sendable {
    static let version = 1

    let v: Int
    let requestId: UUID
    let requester: String

    init(requestId: UUID, requester: String) {
        self.v = Self.version
        self.requestId = requestId
        self.requester = requester
    }

    /// Nil for anything that isn't a version-1 request.
    static func parse(_ value: String) -> QueueTakeoverRequest? {
        guard let request = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)),
              request.v == version
        else { return nil }
        return request
    }

    func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Encoding three plain fields cannot fail.
        let data = (try? encoder.encode(self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

extension QueueTakeoverRequest {
    /// Longest requester name written to the log.
    static let maxLoggedRequesterLength = 100

    /// The requester as it may go in the runner's log: control characters removed, clipped.
    var loggableRequester: String {
        let scalars = requester.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        let clipped = String(cleaned.prefix(Self.maxLoggedRequesterLength))
        return clipped.isEmpty ? "another Mac" : clipped
    }
}

/// What a queue holder remembers of take-over requests for as long as its source lives: when it
/// first saw each one and which it has acted on or dropped. Its own memory, not timestamps in
/// the request, decides what is new and what is stale, so clocks on the two Macs don't matter.
struct TakeoverRequestMemory {
    enum Verdict: Equatable {
        /// Nothing to act on.
        case ignore
        /// A request to grant once no VM is waiting for its job.
        case wait
        /// Hand the queue over; the requester's name, ready for the log.
        case release(requester: String)
    }

    private var firstSeen: [UUID: Date] = [:]
    private var settled: Set<UUID> = []

    mutating func judge(_ request: QueueTakeoverRequest?, ownerName: String, now: Date, timeout: Duration, isVMAwaitingJob: Bool) -> Verdict {
        guard let request, request.requester != ownerName, !settled.contains(request.requestId) else { return .ignore }
        let first = firstSeen[request.requestId] ?? now
        firstSeen[request.requestId] = first
        if now.timeIntervalSince(first) > timeout.seconds {
            settled.insert(request.requestId)
            return .ignore
        }
        if isVMAwaitingJob { return .wait }
        settled.insert(request.requestId)
        return .release(requester: request.loggableRequester)
    }
}
