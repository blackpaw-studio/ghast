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
