import Testing
import Foundation
@testable import Ghast

/// A sleeper the test steps: each sleep parks until `wake()` or until its task is cancelled.
/// `wake()` moves the clock by the longest parked sleep, as if that much time had passed.
@MainActor final class SteppedSleeper {
    private(set) var requested: [Duration] = []
    private var parked: [UUID: (duration: Duration, continuation: CheckedContinuation<Void, Error>)] = [:]
    private let clock: FakeClock

    init(clock: FakeClock) { self.clock = clock }

    var parkedCount: Int { parked.count }

    nonisolated var sleeper: Sleeper {
        { [self] duration in try await self.sleep(duration) }
    }

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await park(id, duration)
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func park(_ id: UUID, _ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                parked[id] = (duration, continuation)
            }
        }
    }

    private func cancel(_ id: UUID) {
        parked.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    /// Ends every parked sleep, moving the clock by the longest.
    func wake() {
        let woken = parked
        parked = [:]
        if let longest = woken.values.map(\.duration).max() { clock.advance(by: longest.seconds) }
        woken.values.forEach { $0.continuation.resume() }
    }
}

@MainActor @Suite struct ScaleSetTakeoverTests {
    let clock = FakeClock()
    let demand = DemandRecorder()
    let channel = FakeTakeoverChannel()
    let sleeps: SteppedSleeper

    init() { sleeps = SteppedSleeper(clock: clock) }

    private static let conflict = FakeTransport.Reply.json("", status: 409)
    private static let sessionsPath = "/abc/_apis/runtime/runnerscalesets/9/sessions"

    private func makeSource(_ replies: [FakeTransport.Reply]) -> (ScaleSetDemandSource, FakeTransport) {
        let transport = FakeTransport([ScaleSetReplies.connection(exp: clock.now().addingTimeInterval(3600)), ScaleSetReplies.list([9])] + replies)
        let client = ActionsServiceClient(
            scope: .repository(fullName: "octo/ghast"), api: MockGitHubAPIService(),
            transport: transport, clock: clock, sleeper: { _ in }
        )
        let source = ScaleSetDemandSource(
            name: "mac-vm", groupID: { 1 }, client: client, transport: transport, ownerName: "Dionysus",
            takeover: channel, sleeper: sleeps.sleeper, clock: clock,
            timing: QueueTiming(reconcileInterval: .seconds(1_000_000)) // recovery has its own suite
        )
        return (source, transport)
    }

    private func start(_ source: ScaleSetDemandSource, context: DemandRunContext? = nil) -> Task<Void, Error> {
        let context = context ?? demand.context
        return Task { try await source.run(context) }
    }

    /// Yields until `condition` holds; records an issue if it never does.
    private func settle(_ what: Comment, _ condition: () async -> Bool) async {
        for _ in 0..<20_000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("never settled: \(what)")
    }

    private func stop(_ task: Task<Void, Error>) async {
        task.cancel()
        _ = await task.result
    }

    private func calls(_ transport: FakeTransport) async -> [String] {
        await transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }
    }

    private func sessionCreates(_ transport: FakeTransport) async -> Int {
        await calls(transport).filter { $0 == "POST \(Self.sessionsPath)" }.count
    }

    private func request(from requester: String, id: UUID = UUID()) -> TakeoverRead {
        .value(QueueTakeoverRequest(requestId: id, requester: requester).encoded(), etag: nil)
    }

    // MARK: - Requester

    /// Runs until the source stands by, parked in its first conflict wait.
    private func standBy(_ source: ScaleSetDemandSource) async -> Task<Void, Error> {
        let task = start(source)
        await settle("standing by") { demand.queue.last == .heldElsewhere && sleeps.parkedCount == 1 }
        return task
    }

    @Test("Take Over writes a v1 request naming this Mac and retries every 2 s; holding the queue deletes it")
    func takeOver() async throws {
        let (source, transport) = makeSource([Self.conflict, Self.conflict, Self.conflict, ScaleSetReplies.session(), .hang])
        let task = await standBy(source)

        source.requestTakeover()
        await settle("asked") { channel.writes.count == 1 && sleeps.parkedCount == 1 && sleeps.requested.count == 2 }
        let request = try #require(channel.requests.first)
        #expect(request.v == 1)
        #expect(request.requester == "Dionysus")
        #expect(demand.queue == [.connecting, .heldElsewhere, .takingOver])

        for _ in 0..<2 {
            sleeps.wake()
            await settle("next attempt") { sleeps.parkedCount == 1 }
        }
        sleeps.wake()
        await settle("holding") { demand.queue.last == .holding && sleeps.parkedCount == 1 }

        #expect(sleeps.requested == [.seconds(10), .seconds(2), .seconds(2), .seconds(2), .seconds(15)])
        #expect(demand.queue == [.connecting, .heldElsewhere, .takingOver, .holding])
        #expect(channel.deleteCount == 1)
        #expect(demand.logs.contains("Took the job queue from another Mac"))
        #expect(await sessionCreates(transport) == 4)
        await stop(task)
    }

    @Test("Take Over pressed while the session is being created is dropped once this Mac holds the queue")
    func pressDuringCreate() async throws {
        channel.reads = [.success(request(from: "Apollo"))]
        let (source, transport) = makeSource([
            Self.conflict, .gated(ScaleSetReplies.session()), .hang, ScaleSetReplies.noContent, Self.conflict, .hang,
        ])
        let task = await standBy(source)
        sleeps.wake()
        await settle("creating") { await transport.isWaitingAtGate }

        source.requestTakeover()
        await transport.openGate()
        // Holding, then handing the queue to Apollo, then another Mac has it again.
        await settle("handed off") { demand.queue.last == .released(.takeover) && sleeps.parkedCount == 1 }
        sleeps.wake()
        await settle("standing by again") { demand.queue.last == .heldElsewhere && sleeps.parkedCount == 1 }

        #expect(channel.writes.isEmpty)
        #expect(sleeps.requested.last == .seconds(10))
        #expect(demand.queue == [.connecting, .heldElsewhere, .holding, .released(.takeover), .heldElsewhere])
        await stop(task)
    }

    @Test("a standby parked in a 60 s wait asks at once, without waiting the sleep out")
    func wakesStandby() async throws {
        demand.role = .standby
        let (source, _) = makeSource(Array(repeating: Self.conflict, count: 6) + [.hang])
        let task = await standBy(source)
        for _ in 0..<4 {
            sleeps.wake()
            await settle("next conflict wait") { sleeps.parkedCount == 1 }
        }
        #expect(sleeps.requested.last == .seconds(60))

        source.requestTakeover()
        await settle("asked") { channel.writes.count == 1 && sleeps.parkedCount == 1 && sleeps.requested.count == 6 }

        #expect(sleeps.requested == [5, 10, 20, 40, 60, 2].map { Duration.seconds($0) })
        #expect(demand.queue.last == .takingOver)
        await stop(task)
    }

    @Test("no answer within 2 min deletes the request, stands by again with a note, and returns to the role's pace")
    func timesOut() async throws {
        let (source, _) = makeSource(Array(repeating: Self.conflict, count: 80) + [.hang])
        let task = await standBy(source)
        source.requestTakeover()
        await settle("asked") { channel.writes.count == 1 && sleeps.parkedCount == 1 && sleeps.requested.count == 2 }

        for _ in 0..<70 where channel.deleteCount == 0 {
            sleeps.wake()
            await settle("next attempt") { sleeps.parkedCount == 1 }
        }

        #expect(channel.deleteCount == 1)
        #expect(demand.queue == [.connecting, .heldElsewhere, .takingOver, .heldElsewhere])
        #expect(demand.notes == [.noResponse])
        #expect(demand.logs.contains("The other Mac didn't hand over the job queue"))
        #expect(sleeps.requested.last == .seconds(10))
        // 2 min of 2 s retries.
        #expect(sleeps.requested.dropFirst().dropLast().allSatisfy { $0 == .seconds(2) })
        await stop(task)
    }

    @Test("a refused write leaves a note and keeps standing by")
    func askFails() async throws {
        let (source, _) = makeSource([Self.conflict, Self.conflict, .hang])
        channel.writeError = GitHubAPIError.httpStatus(403)
        let task = await standBy(source)

        source.requestTakeover()
        await settle("note") { !demand.notes.isEmpty && sleeps.parkedCount == 1 && sleeps.requested.count == 2 }

        #expect(demand.notes == [.askFailed(reason: GitHubAPIError.httpStatus(403).localizedDescription)])
        #expect(demand.queue == [.connecting, .heldElsewhere])
        #expect(sleeps.requested == [.seconds(10), .seconds(10)])
        #expect(channel.deleteCount == 0)
        await stop(task)
    }

    @Test("Stop or sleep while taking over deletes the request")
    func closeAbandons() async throws {
        let (source, _) = makeSource([Self.conflict, .hang])
        let task = await standBy(source)
        source.requestTakeover()
        await settle("taking over") { demand.queue.last == .takingOver && sleeps.parkedCount == 1 }

        await stop(task)
        await source.close()

        #expect(channel.deleteCount == 1)
        await source.close()
        #expect(channel.deleteCount == 1)
    }

    @Test("a failure while taking over deletes the request before it is thrown")
    func failureAbandons() async throws {
        let (source, _) = makeSource([Self.conflict, .json("", status: 404)])
        let task = await standBy(source)
        source.requestTakeover()
        await settle("taking over") { demand.queue.last == .takingOver && sleeps.parkedCount == 1 }

        sleeps.wake()
        let result = await task.result

        #expect(throws: (any Error).self) { try result.get() }
        #expect(channel.deleteCount == 1)
    }

    // MARK: - Holder

    /// Runs until the source holds the queue and its take-over watch is parked.
    private func hold(_ source: ScaleSetDemandSource, context: DemandRunContext? = nil) async -> Task<Void, Error> {
        let task = start(source, context: context)
        await settle("holding") { demand.queue.last == .holding && sleeps.parkedCount == 1 }
        return task
    }

    @Test("Take Over does nothing unless another Mac holds the queue")
    func ignoredWhileHolding() async throws {
        let (source, _) = makeSource([ScaleSetReplies.session(), .hang])
        let task = await hold(source)

        source.requestTakeover()
        await Task.yield()

        #expect(channel.writes.isEmpty)
        #expect(demand.queue == [.connecting, .holding])
        await stop(task)
    }

    @Test("a new request deletes the session, names the requester, and waits out the handoff window")
    func releases() async throws {
        channel.reads = [.success(request(from: "Apollo"))]
        let (source, transport) = makeSource([ScaleSetReplies.session(), .hang, ScaleSetReplies.noContent, Self.conflict, .hang])
        let task = start(source)

        await settle("released") { demand.queue.last == .released(.takeover) && sleeps.parkedCount == 1 }
        #expect(await calls(transport).contains("DELETE \(Self.sessionsPath)/s-1"))
        #expect(demand.logs.contains("Handing the job queue to Apollo"))
        #expect(sleeps.requested.last == .seconds(30))

        sleeps.wake()
        await settle("retrying") { demand.queue.last == .heldElsewhere }
        #expect(demand.queue == [.connecting, .holding, .released(.takeover), .heldElsewhere])
        #expect(await sessionCreates(transport) == 2)
        await stop(task)
    }

    @Test("a request from this Mac, a bad payload or another version is ignored", arguments: [
        #"{"v":1,"requestId":"6F9619FF-8B86-D011-B42D-00C04FC964FF","requester":"Dionysus"}"#,
        "junk",
        #"{"v":2,"requestId":"6F9619FF-8B86-D011-B42D-00C04FC964FF","requester":"Apollo"}"#,
    ])
    func ignores(value: String) async throws {
        channel.steadyRead = .value(value, etag: nil)
        let (source, transport) = makeSource([ScaleSetReplies.session(), .hang])
        let task = await hold(source)
        sleeps.wake()
        await settle("read again") { channel.readCount == 2 && sleeps.parkedCount == 1 }

        #expect(demand.queue == [.connecting, .holding])
        #expect(!(await calls(transport)).contains { $0.hasPrefix("DELETE") })
        await stop(task)
    }

    @Test("a request already acted on is ignored after this Mac takes the queue back")
    func ignoresSettled() async throws {
        channel.steadyRead = request(from: "Apollo")
        let (source, transport) = makeSource([
            ScaleSetReplies.session(), .hang, ScaleSetReplies.noContent, ScaleSetReplies.session(id: "s-2"), .hang,
        ])
        let task = start(source)
        await settle("released") { demand.queue.last == .released(.takeover) && sleeps.parkedCount == 1 }

        sleeps.wake()
        await settle("holding again") { demand.queue.last == .holding && sleeps.parkedCount == 1 && channel.readCount == 2 }

        #expect(demand.queue == [.connecting, .holding, .released(.takeover), .holding])
        #expect(await calls(transport).filter { $0.hasPrefix("DELETE") }.count == 1)
        await stop(task)
    }

    @Test("the holder waits while a VM waits for its job, then releases within one 2 s tick")
    func waitsForAwaitingVM() async throws {
        demand.hasVMAwaitingJob = true
        channel.reads = [.success(request(from: "Apollo"))]
        let (source, _) = makeSource([ScaleSetReplies.session(), .hang, ScaleSetReplies.noContent, .hang])
        let task = await hold(source)

        for _ in 0..<3 {
            #expect(sleeps.requested.last == .seconds(2))
            sleeps.wake()
            await settle("next tick") { sleeps.parkedCount == 1 }
        }
        #expect(demand.queue == [.connecting, .holding])

        demand.hasVMAwaitingJob = false
        sleeps.wake()
        await settle("released") { demand.queue.last == .released(.takeover) }
        #expect(channel.readCount == 1)
        await stop(task)
    }

    @Test("a request still there 2 min after it was first seen is dropped")
    func dropsStale() async throws {
        demand.hasVMAwaitingJob = true
        channel.steadyRead = request(from: "Apollo")
        let (source, transport) = makeSource([ScaleSetReplies.session(), .hang])
        let task = await hold(source)

        clock.advance(by: 121)
        demand.hasVMAwaitingJob = false
        sleeps.wake()
        await settle("read again") { channel.readCount == 2 && sleeps.parkedCount == 1 }

        #expect(demand.queue == [.connecting, .holding])
        #expect(!(await calls(transport)).contains { $0.hasPrefix("DELETE") })
        await stop(task)
    }

    @Test("the holder reads every 15 s and sends the last ETag")
    func pollsWithETag() async throws {
        var readTimes: [Date] = []
        channel.onRead = { [clock] in readTimes.append(clock.now()) }
        channel.reads = [.success(.value(nil, etag: "e1")), .success(.notModified)]
        let (source, _) = makeSource([ScaleSetReplies.session(), .hang])
        let task = await hold(source)

        for reads in 2...3 {
            sleeps.wake()
            await settle("read \(reads)") { channel.readCount == reads && sleeps.parkedCount == 1 }
        }

        #expect(channel.readETags == [nil, "e1", "e1"])
        #expect(zip(readTimes, readTimes.dropFirst()).map { $1.timeIntervalSince($0) } == [15, 15])
        #expect(sleeps.requested == [.seconds(15), .seconds(15), .seconds(15)])
        await stop(task)
    }

    @Test("failed reads stay out of the runner's log and the holder keeps listening")
    func readFailures() async throws {
        channel.reads = Array(repeating: .failure(GitHubAPIError.serverError(502)), count: 3)
        let (source, _) = makeSource([ScaleSetReplies.session(), .hang])
        let task = await hold(source)

        for reads in 2...4 {
            sleeps.wake()
            await settle("read \(reads)") { channel.readCount == reads && sleeps.parkedCount == 1 }
        }

        #expect(demand.logs.isEmpty)
        #expect(demand.queue == [.connecting, .holding])
        await stop(task)
    }

    @Test("an idle standby still yields the queue while the watch runs")
    func standbyStillYields() async throws {
        var idleReads = 0
        let idleStart = clock.now()
        var context = demand.context
        context.role = { .standby }
        context.idleSince = { [clock] in
            idleReads += 1
            if idleReads == 2 { clock.advance(by: 300) }
            return idleStart
        }
        let (source, transport) = makeSource([ScaleSetReplies.session(), ScaleSetReplies.noMessage, ScaleSetReplies.noContent, .hang])
        let task = start(source, context: context)

        await settle("handed off") { demand.queue.last == .released(.handoff) && sleeps.parkedCount == 1 }

        #expect(demand.queue == [.connecting, .holding, .released(.handoff)])
        #expect(await calls(transport).contains("DELETE \(Self.sessionsPath)/s-1"))
        #expect(sleeps.requested.last == .seconds(30))
        await stop(task)
    }
}
