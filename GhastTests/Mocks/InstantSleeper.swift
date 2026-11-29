import Foundation
@testable import Ghast

/// A sleeper that returns at once and remembers what it was asked to wait for.
final class InstantSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []

    var requested: [Duration] { lock.withLock { durations } }

    var sleeper: Sleeper {
        { [self] duration in lock.withLock { durations.append(duration) } }
    }
}
