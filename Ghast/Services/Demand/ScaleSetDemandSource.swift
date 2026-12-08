import Foundation
import os

/// Demand from a runner scale set named after the runner (github.com/actions/scaleset
/// `listener.go`): find or create the set, open a message session, report
/// `totalAssignedJobs` from the session and each message, acquire available jobs (which is
/// what assigns them to the set), and acknowledge every message. A job whose `JobAvailable`
/// never arrived is still found: the listing of acquirable jobs is read when the session
/// starts or the statistics show unannounced jobs, and every `reconcileInterval` while holding.
@MainActor
final class ScaleSetDemandSource: JobDemandSource {
    private static let logger = Logger(subsystem: "net.evancoleman.ghast", category: "scaleset")

    private let name: String
    private let groupID: @MainActor () async throws -> Int
    private let client: ActionsServiceClient
    private let transport: any HTTPTransport
    private let ownerName: String
    private let takeover: (any QueueTakeoverChannel)?
    private let sleeper: Sleeper
    private let clock: any AppClock
    private let timing: QueueTiming
    private let retry: ActionsServiceClient.RetryPolicy
    private var scaleSetID: Int?
    private var session: ScaleSetMessageSession?
    /// The queue status last reported; Take Over acts only on `.heldElsewhere`.
    private var reportedQueue: JobQueueStatus?
    /// Take Over was pressed and its request isn't written yet.
    private var isTakeoverWanted = false
    /// The request this Mac wrote and waits on, and when it gives up.
    private var pendingTakeover: (id: UUID, deadline: Date)?
    /// The conflict wait in progress; Take Over cancels it to act at once.
    private var conflictSleep: Task<Void, any Error>?
    /// Take-over requests this Mac has seen while holding the queue.
    private var takeoverMemory = TakeoverRequestMemory()

    /// Why holding the queue ended without an error.
    private enum HoldEnd {
        /// An idle standby gives the queue up.
        case yield
        /// Another Mac asked for the queue (the requester, ready for the log).
        case takeover(requester: String)
    }

    /// - Parameters:
    ///   - name: The runner's name, which is the scale set's name and its `runs-on` label.
    ///   - groupID: Resolves the runner group the set lives in.
    ///   - ownerName: Shown as the session's owner on GitHub (the Mac's name), and named as
    ///     the requester of a take-over.
    ///   - takeover: Where take-over requests are written and read; nil for a source that
    ///     neither asks for the queue nor hands it over.
    ///   - sleeper, retry: The wait between retries of a failed poll on the same session.
    ///   - clock, timing: When this Mac retries a queue another Mac holds, and when a standby
    ///     gives the queue up.
    init(
        name: String,
        groupID: @escaping @MainActor () async throws -> Int,
        client: ActionsServiceClient,
        transport: any HTTPTransport,
        ownerName: String,
        takeover: (any QueueTakeoverChannel)?,
        sleeper: @escaping Sleeper,
        clock: any AppClock = SystemClock(),
        timing: QueueTiming = .standard,
        retry: ActionsServiceClient.RetryPolicy = .init()
    ) {
        self.sleeper = sleeper
        self.clock = clock
        self.timing = timing
        self.retry = retry
        self.name = name
        self.groupID = groupID
        self.client = client
        self.transport = transport
        self.ownerName = ownerName
        self.takeover = takeover
    }

    /// The set's id: looked up by name in its group, created when there is none.
    func ensureScaleSet() async throws -> Int {
        if let scaleSetID { return scaleSetID }
        let group = try await groupID()
        let set: ScaleSet
        if let existing = try await client.scaleSet(named: name, groupID: group) {
            set = existing
        } else {
            set = try await client.createScaleSet(name: name, groupID: group)
            Self.logger.info("Created scale set \(set.id) for \(self.name, privacy: .public)")
        }
        scaleSetID = set.id
        return set.id
    }

    /// Holds the job queue and listens on it. Another Mac holding it is waited out here (never
    /// thrown); a standby that sits idle, or a holder another Mac asks to let go, gives the
    /// queue up for the handoff window and then takes it again if no one else did.
    func run(_ context: DemandRunContext) async throws {
        let id = try await ensureScaleSet()
        report(.connecting, context)
        while true {
            let (session, heldSince, statistics) = try await takeQueue(id, context)
            let end: HoldEnd
            do {
                end = try await hold(session, context, heldSince: heldSince, initial: statistics)
            } catch {
                await cleanUp(after: error, session: session)
                throw error
            }
            await closeUncancelled(session)
            switch end {
            case .yield:
                report(.released(.handoff), context)
            case let .takeover(requester):
                context.onLog("Handing the job queue to \(requester)")
                report(.released(.takeover), context)
            }
            try await sleeper(timing.handoffWindow)
        }
    }

    private func report(_ status: JobQueueStatus, _ context: DemandRunContext) {
        reportedQueue = status
        context.onQueue(status)
    }

    /// Opens the message session, retrying while another Mac holds it. A primary retries at a
    /// fixed pace, a standby backs off, and a take-over retries every `takeoverRetryInterval`.
    /// Reports `.heldElsewhere` once per streak of conflicts.
    private func takeQueue(_ scaleSetID: Int, _ context: DemandRunContext) async throws -> (ScaleSetMessageSession, heldSince: Date, statistics: ScaleSetStatistics) {
        var conflicts = 0
        while true {
            try Task.checkCancellation()
            let session = ScaleSetMessageSession(client: client, scaleSetID: scaleSetID, transport: transport)
            self.session = session
            do {
                let created = try await session.create(ownerName: ownerName)
                guard let statistics = created.statistics else { throw ScaleSetError.badResponse("session statistics missing") }
                let tookOver = pendingTakeover != nil
                // Also drops a Take Over pressed while this create was in flight: this Mac
                // holds the queue now, so it must not ask the next time another Mac has it.
                await endTakeover()
                if tookOver { context.onLog("Took the job queue from another Mac") }
                report(.holding, context)
                context.onDemand(statistics.totalAssignedJobs)
                return (session, clock.now(), statistics)
            } catch ScaleSetError.conflict {
                self.session = nil
                if conflicts == 0 { report(.heldElsewhere, context) }
                try await waitOutConflict(context, streak: conflicts)
                conflicts += 1
            } catch {
                await cleanUp(after: error, session: session)
                if !error.isCancellation { await endTakeover() }
                throw error
            }
        }
    }

    // MARK: - Take-over (requester)

    func requestTakeover() {
        guard takeover != nil, reportedQueue == .heldElsewhere, pendingTakeover == nil else { return }
        isTakeoverWanted = true
        conflictSleep?.cancel()
    }

    /// The wait before the next try for a queue another Mac holds. Take Over pressed during
    /// the wait cuts it short: the request is written at once and the take-over pace begins.
    /// A take-over past its deadline is given up here, back to the role's pace.
    private func waitOutConflict(_ context: DemandRunContext, streak: Int) async throws {
        while true {
            if let pending = pendingTakeover, clock.now() >= pending.deadline {
                await endTakeover()
                context.onLog("The other Mac didn't hand over the job queue")
                report(.heldElsewhere, context)
                context.onTakeoverNote(.noResponse)
            }
            if isTakeoverWanted { try await askForQueue(context) }
            let wait = pendingTakeover == nil ? timing.conflictWait(role: context.role(), streak: streak) : timing.takeoverRetryInterval
            guard try await sleepUnlessTakeover(wait) else { return }
        }
    }

    /// Writes the take-over request. A refused write leaves a note and this Mac standing by.
    private func askForQueue(_ context: DemandRunContext) async throws {
        isTakeoverWanted = false
        guard pendingTakeover == nil, let takeover else { return }
        let request = QueueTakeoverRequest(requestId: UUID(), requester: ownerName)
        let deadline = clock.now().addingTimeInterval(timing.takeoverTimeout.seconds)
        do {
            try await takeover.write(request.encoded())
        } catch {
            if error.isCancellation {
                // The write may have landed: Stop's `close()` deletes it.
                pendingTakeover = (request.requestId, deadline)
                throw error
            }
            context.onTakeoverNote(.askFailed(reason: error.localizedDescription))
            return
        }
        pendingTakeover = (request.requestId, deadline)
        report(.takingOver, context)
    }

    /// Forgets the take-over and deletes its request: best effort, and not cut short by Stop.
    private func endTakeover() async {
        isTakeoverWanted = false
        guard pendingTakeover != nil, let takeover else { return }
        pendingTakeover = nil
        do {
            try await Task { try await takeover.delete() }.value
        } catch {
            Self.logger.notice("Could not delete the take-over request: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Sleeps for `duration`; true when Take Over cut the sleep short.
    private func sleepUnlessTakeover(_ duration: Duration) async throws -> Bool {
        let sleeper = sleeper
        let sleep = Task { try await sleeper(duration) }
        conflictSleep = sleep
        defer { conflictSleep = nil }
        _ = await withTaskCancellationHandler {
            await sleep.result
        } onCancel: {
            sleep.cancel()
        }
        try Task.checkCancellation()
        return isTakeoverWanted
    }

    /// A retry opens a new session, so this one must go first or the next create gets 409.
    /// On cancellation `close()` does it, from the stop path.
    private func cleanUp(after error: any Error, session: ScaleSetMessageSession) async {
        if !error.isCancellation { await closeUncancelled(session) }
        // The set (or its session) is gone: the next run finds or creates the set again.
        if case ScaleSetError.notFound = error { scaleSetID = nil }
    }

    // MARK: - Holding

    /// Listens on the queue and, with a take-over channel, watches it for requests. A granted
    /// request cancels the listening (an ack in flight still completes); a listen that ends
    /// (a standby's yield, or a failure) stops the watch.
    private func hold(_ session: ScaleSetMessageSession, _ context: DemandRunContext, heldSince: Date, initial: ScaleSetStatistics) async throws -> HoldEnd {
        guard let takeover else {
            try await listen(session, context, heldSince: heldSince, initial: initial)
            return .yield
        }
        let listening = Task { try await self.listen(session, context, heldSince: heldSince, initial: initial) }
        let watching = Task {
            let requester = try await self.watchTakeover(takeover, context)
            listening.cancel()
            return requester
        }
        let listened = await withTaskCancellationHandler {
            await listening.result
        } onCancel: {
            listening.cancel()
            watching.cancel()
        }
        watching.cancel()
        if case let .success(requester) = await watching.result, !Task.isCancelled {
            return .takeover(requester: requester)
        }
        try listened.get()
        return .yield
    }

    /// Reads the take-over request every `takeoverPollInterval` (sending the last ETag) and
    /// returns the requester once a new request may be granted: at once, or as soon as no VM
    /// is waiting for its job (re-checked every `takeoverRetryInterval`). A failed read is
    /// logged once per streak and never ends the hold.
    private func watchTakeover(_ takeover: any QueueTakeoverChannel, _ context: DemandRunContext) async throws -> String {
        var etag: String?
        var request: QueueTakeoverRequest?
        var lastRead: Date?
        var isFailing = false
        while true {
            try Task.checkCancellation()
            if lastRead.map({ clock.now().timeIntervalSince($0) >= timing.takeoverPollInterval.seconds }) ?? true {
                lastRead = clock.now()
                do {
                    if case let .value(value, newETag) = try await takeover.read(etag: etag) {
                        etag = newETag
                        request = value.flatMap(QueueTakeoverRequest.parse)
                    }
                    isFailing = false
                } catch {
                    if error.isCancellation { throw error }
                    if !isFailing {
                        Self.logger.notice("Could not read the take-over request: \(error.localizedDescription, privacy: .public)")
                    }
                    isFailing = true
                }
            }
            let verdict = takeoverMemory.judge(
                request, ownerName: ownerName, now: clock.now(), timeout: timing.takeoverTimeout,
                isVMAwaitingJob: context.hasVMAwaitingJob()
            )
            switch verdict {
            case let .release(requester): return requester
            case .wait: try await sleeper(timing.takeoverRetryInterval)
            case .ignore: try await sleeper(timing.takeoverPollInterval)
            }
        }
    }

    /// Polls until cancelled or a failure; returns early only when a standby yields the queue.
    private func listen(_ session: ScaleSetMessageSession, _ context: DemandRunContext, heldSince: Date, initial: ScaleSetStatistics) async throws {
        var lastMessageID = 0
        var assigned = initial.totalAssignedJobs
        var lastRecovery = clock.now()
        if initial.totalAvailableJobs > 0 {
            await recover(session, context, assigned: assigned)
        }
        while true {
            try Task.checkCancellation()
            let shouldYield = timing.shouldYield(role: context.role(), idleSince: context.idleSince(), heldSince: heldSince, now: clock.now())
            if shouldYield { return }
            if clock.now().timeIntervalSince(lastRecovery) >= timing.reconcileInterval.seconds {
                lastRecovery = clock.now()
                await recover(session, context, assigned: assigned)
            }
            guard let message = try await poll(session, lastID: lastMessageID) else { continue }
            if let type = message.unsupportedType {
                // Only the type is logged: the body may hold anything.
                Self.logger.notice("Skipping a message of unsupported type \(type, privacy: .public)")
                lastMessageID = message.messageID
                let messageID = message.messageID
                try await Task { try await session.ack(id: messageID) }.value
                continue
            }
            if !message.undecodableElementTypes.isEmpty {
                Self.logger.error("Skipped undecodable message elements of type \(message.undecodableElementTypes.joined(separator: ", "), privacy: .public)")
            }
            let available = message.jobsAvailable.map(\.runnerRequestID)
            if !available.isEmpty {
                _ = try await session.acquire(requestIDs: available)
            }
            if let statistics = message.statistics {
                assigned = statistics.totalAssignedJobs
                context.onDemand(statistics.totalAssignedJobs)
                // Jobs the statistics count but no element announced: the message that
                // carried them was lost or unreadable.
                if statistics.totalAvailableJobs > available.count {
                    lastRecovery = clock.now()
                    await recover(session, context, assigned: assigned + available.count, logsToRunner: false)
                }
            }
            lastMessageID = message.messageID
            // Acknowledged even when Stop cancels this task, as the reference does.
            let messageID = message.messageID
            try await Task { try await session.ack(id: messageID) }.value
        }
    }

    /// Acquires the queued jobs the service lists for this set that no message announced, up to
    /// the capacity `assigned` jobs leave. Best effort: a failure is logged and the next
    /// trigger tries again, since the messages keep flowing (acquiring is idempotent, so
    /// overlap with a `JobAvailable` is harmless). Never throws, so Stop still acknowledges.
    private func recover(_ session: ScaleSetMessageSession, _ context: DemandRunContext, assigned: Int, logsToRunner: Bool = true) async {
        let room = ScaleSetMessageSession.maxCapacity - assigned
        guard room > 0 else { return }
        do {
            let ids = try await session.acquirableJobIDs()
            guard !ids.isEmpty else { return }
            let acquired = try await session.acquire(requestIDs: Array(ids.prefix(room)))
            guard !acquired.isEmpty else { return }
            // Statistics can run ahead of the messages (a matrix announces its jobs in separate
            // ones), so only the session start and the timer can say "wasn't announced".
            guard logsToRunner else {
                Self.logger.notice("Acquired \(acquired.count) job(s) the statistics counted as available")
                return
            }
            let jobs = acquired.count == 1 ? "1 queued job that wasn't" : "\(acquired.count) queued jobs that weren't"
            context.onLog("Picked up \(jobs) announced")
        } catch {
            guard !error.isCancellation else { return }
            Self.logger.notice("Could not pick up queued jobs: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// One poll, retried on the same session after a transient failure (as the reference's
    /// HTTP client does), waiting the backoff or the server's Retry-After, whichever is longer.
    /// Anything else, or a failure past the retry limit, throws and the session is reopened.
    private func poll(_ session: ScaleSetMessageSession, lastID: Int) async throws -> ScaleSetMessage? {
        var attempt = 0
        while true {
            do {
                return try await session.nextMessage(lastID: lastID)
            } catch let error as ScaleSetError {
                guard attempt < retry.maxRetries, let wait = Self.pollRetryWait(error, attempt: attempt + 1, retry: retry) else { throw error }
                attempt += 1
                Self.logger.notice("Message poll failed (\(error.localizedDescription, privacy: .public)); retry \(attempt)")
                try await sleeper(wait)
            }
        }
    }

    /// The wait before retry `attempt` of a poll that failed with `error`; nil when a retry
    /// on the same session cannot help.
    private static func pollRetryWait(_ error: ScaleSetError, attempt: Int, retry: ActionsServiceClient.RetryPolicy) -> Duration? {
        let backoff = retry.wait(beforeRetry: attempt)
        switch error {
        case .transient: return backoff
        case let .rateLimited(retryAfter): return max(backoff, .seconds(retryAfter ?? 0))
        case .authRejected, .notFound, .conflict, .badRequest, .badResponse: return nil
        }
    }

    func jitConfig(runnerName: String, workFolder: String) async throws -> GitHubJITConfig {
        let id = try await ensureScaleSet()
        do {
            return try await client.jitConfig(scaleSetID: id, name: runnerName, workFolder: workFolder)
        } catch ScaleSetError.notFound {
            // The set is gone (deleted on GitHub): find or create it again next time.
            if scaleSetID == id { scaleSetID = nil }
            throw ScaleSetError.notFound
        }
    }

    func close() async {
        await endTakeover()
        guard let session else { return }
        await closeUncancelled(session)
    }

    private func closeUncancelled(_ session: ScaleSetMessageSession) async {
        if self.session === session { self.session = nil }
        do {
            try await Task { try await session.close() }.value
        } catch {
            Self.logger.notice("Could not delete the message session: \(error.localizedDescription, privacy: .public)")
        }
    }

    func deleteRemote() async throws {
        let id: Int
        if let scaleSetID {
            id = scaleSetID
        } else {
            guard let set = try await client.scaleSet(named: name, groupID: try await groupID()) else { return }
            id = set.id
        }
        try await client.deleteScaleSet(id: id)
        scaleSetID = nil
    }
}
