import Foundation
@testable import Ghast

/// A sleeper that only wakes when the test says so. With `wakesOnCancel`, a sleep also ends
/// (throwing `CancellationError`) when its task is cancelled, as `Task.sleep` does; by default
/// it ignores cancellation.
@MainActor
final class ManualSleeper {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var cancellable: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private(set) var requested: [Duration] = []
    private let wakesOnCancel: Bool

    init(wakesOnCancel: Bool = false) {
        self.wakesOnCancel = wakesOnCancel
    }

    nonisolated var sleeper: Sleeper {
        let sleeper: Sleeper = { [self] duration in
            try await self.sleepAsSleeper(duration)
        }
        return sleeper
    }

    func sleep(_ duration: Duration) async {
        requested.append(duration)
        await withCheckedContinuation { waiting.append($0) }
    }

    private func sleepAsSleeper(_ duration: Duration) async throws {
        guard wakesOnCancel else { return await sleep(duration) }
        requested.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await park(id)
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func park(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                cancellable[id] = continuation
            }
        }
    }

    private func cancel(_ id: UUID) {
        cancellable.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    /// Wakes every sleeper still waiting.
    func wakeAll() {
        let woken = waiting
        waiting.removeAll()
        woken.forEach { $0.resume() }
        let parked = cancellable
        cancellable.removeAll()
        parked.values.forEach { $0.resume() }
    }
}
