import Foundation

/// Why a take-over of the job queue didn't happen; shown under the runner's status until the
/// next queue status change.
enum QueueTakeoverNote: Sendable, Equatable {
    /// The other Mac didn't let go before the take-over timed out.
    case noResponse
    /// The request couldn't be written.
    case askFailed(reason: String)

    var text: String {
        switch self {
        case .noResponse: "Couldn't take over: the other Mac didn't respond. It may be asleep or running an older Ghast."
        case let .askFailed(reason): "Couldn't ask the other Mac: \(reason)"
        }
    }
}
