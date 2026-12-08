import Testing
import Foundation
@testable import Ghast

@Suite("TartBackend job queue")
@MainActor
struct TartBackendQueueTests {
    /// A started runner with no demand, whose source is running.
    private func start(_ h: TartHarness, role: QueueRole = .primary) async throws -> (LocalRunner, FakeJobDemandSource) {
        let runner = h.addRunner(queueRole: role)
        try await h.service.startRunner(id: runner.id)
        let source = try #require(h.demand.source(runner))
        #expect(await h.settled { source.isRunning })
        return (runner, source)
    }

    @Test("a runner shows connecting until its source says more, then what the source reports")
    func publishesQueueStatus() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        #expect(h.vms(runner)?.queue == .connecting)

        source.emitQueue(.heldElsewhere)
        #expect(h.vms(runner)?.queue == .heldElsewhere)
        source.emitQueue(.holding)
        #expect(h.vms(runner)?.queue == .holding)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("each change of queue status is logged once")
    func logsTransitions() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)

        for status in [JobQueueStatus.heldElsewhere, .heldElsewhere, .holding, .holding, .released(.handoff), .heldElsewhere, .holding] {
            source.emitQueue(status)
        }
        await h.service.stopRunner(id: runner.id)

        let queueLines = h.lines.lines.filter { $0.contains("job queue") }
        #expect(queueLines == [
            "Another Mac has the job queue; standing by",
            "Took the job queue",
            "Handing the job queue back to the primary",
            "Another Mac has the job queue; standing by",
            "Took the job queue",
        ])
    }

    @Test("the source reads the runner's role as it is now, so a change applies without a restart")
    func roleIsLive() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        #expect(source.role == .primary)

        h.service.updateRunner(id: runner.id) { $0.queueRole = .standby }
        #expect(source.role == .standby)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("idle starts at launch, ends with demand or a VM, and restarts when the last VM is gone")
    func idleTracking() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let launched = h.clock.now()
        let (runner, source) = try await start(h)
        #expect(source.idleSince == launched)

        source.emit(1)
        #expect(await h.settled { h.cli.jobsStarted == 1 })
        #expect(source.idleSince == nil)

        let later = launched.addingTimeInterval(900)
        h.clock.set(later)
        source.emit(0)
        h.cli.endJob(try #require(h.cli.currentJobVM), code: 0)
        #expect(await h.settled { h.vms(runner)?.running == 0 && h.vms(runner)?.booting == 0 && source.idleSince != nil })
        #expect(source.idleSince == later)
        await h.service.stopRunner(id: runner.id)
    }

    private func cloneCount(_ h: TartHarness) -> Int { h.log.all.filter { $0.hasPrefix("clone") }.count }

    @Test("losing the queue drops the demand, so a finished VM is not replaced by one for jobs now on another Mac")
    func heldElsewhereClearsDemand() async throws {
        let h = TartHarness(initialDemand: 1)
        defer { h.cleanup() }
        let runner = h.addRunner()
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })
        let vm = try #require(h.cli.currentJobVM)
        let source = try #require(h.demand.source(runner))

        source.emitQueue(.heldElsewhere)
        h.cli.endJob(vm, code: 0)
        #expect(await h.settled { h.log.all.contains("delete \(vm)") && h.vms(runner)?.running == 0 && h.vms(runner)?.booting == 0 })
        for _ in 0..<50 { await Task.yield() }

        #expect(cloneCount(h) == 1)
        #expect(source.idleSince != nil)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("a handoff drops the demand too")
    func handoffClearsDemand() async throws {
        let h = TartHarness(initialDemand: 1)
        defer { h.cleanup() }
        let runner = h.addRunner()
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })
        let vm = try #require(h.cli.currentJobVM)
        let source = try #require(h.demand.source(runner))

        source.emitQueue(.released(.handoff))
        h.cli.endJob(vm, code: 0)
        #expect(await h.settled { h.log.all.contains("delete \(vm)") && h.vms(runner)?.running == 0 && h.vms(runner)?.booting == 0 })
        for _ in 0..<50 { await Task.yield() }

        #expect(cloneCount(h) == 1)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("a source that failed shows connecting while the backoff runs, not the queue it no longer holds")
    func connectingDuringBackoff() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        source.emitQueue(.holding)
        #expect(h.vms(runner)?.queue == .holding)

        source.failRun(DemandSourceError.interrupted(ScaleSetError.transient("HTTP 502")))

        #expect(await h.settled { source.runCount == 2 })
        #expect(h.vms(runner)?.queue == .connecting)
        await h.service.stopRunner(id: runner.id)
    }

    // MARK: Take-over

    @Test("Take Over reaches the source only while another Mac holds the queue")
    func takeOverOnlyWhenHeldElsewhere() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)

        for status in [JobQueueStatus.connecting, .holding, .takingOver, .released(.handoff)] {
            source.emitQueue(status)
            h.backend.takeOverQueue(id: runner.id)
        }
        #expect(source.takeoverRequests == 0)

        source.emitQueue(.heldElsewhere)
        h.backend.takeOverQueue(id: runner.id)
        #expect(source.takeoverRequests == 1)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("a take-over note stays through a repeat of the same status and goes with the next change")
    func noteLifetime() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        source.emitQueue(.heldElsewhere)

        source.emitTakeoverNote(.askFailed(reason: "Forbidden"))
        #expect(h.vms(runner)?.takeoverNote == .askFailed(reason: "Forbidden"))
        source.emitQueue(.heldElsewhere)
        #expect(h.vms(runner)?.takeoverNote == .askFailed(reason: "Forbidden"))

        source.emitQueue(.takingOver)
        #expect(h.vms(runner)?.takeoverNote == nil)
        source.emitQueue(.heldElsewhere)
        source.emitTakeoverNote(.noResponse)
        #expect(h.vms(runner)?.takeoverNote == .noResponse)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("sleep while taking over closes the source and clears the note")
    func sleepWhileTakingOver() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        source.emitQueue(.heldElsewhere)
        source.emitTakeoverNote(.noResponse)
        source.emitQueue(.takingOver)

        h.power.sleep()

        #expect(await h.settled { source.closeCount == 1 })
        #expect(h.vms(runner)?.queue == .released(.sleep))
        #expect(h.vms(runner)?.takeoverNote == nil)
        #expect(h.lines.lines.contains("Released the job queue (sleep)"))
        await h.service.stopRunner(id: runner.id)
    }

    @Test("a sleep clears a take-over note left from standing by")
    func sleepClearsNote() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)
        source.emitQueue(.heldElsewhere)
        source.emitTakeoverNote(.noResponse)

        h.power.sleep()

        #expect(await h.settled { source.closeCount == 1 })
        #expect(h.vms(runner)?.takeoverNote == nil)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("the source logs a take-over's outcome; the backend adds no queue line of its own")
    func takeoverLogLines() async throws {
        let h = TartHarness(initialDemand: nil)
        defer { h.cleanup() }
        let (runner, source) = try await start(h)

        for status in [JobQueueStatus.heldElsewhere, .takingOver, .heldElsewhere, .takingOver, .holding, .released(.takeover)] {
            source.emitQueue(status)
        }
        await h.service.stopRunner(id: runner.id)

        #expect(h.lines.lines.filter { $0.contains("job queue") } == ["Another Mac has the job queue; standing by"])
    }

    @Test("the source can tell when a registered VM is waiting for its job")
    func awaitingVM() async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        try await h.service.startRunner(id: runner.id)
        let source = try #require(h.demand.source(runner))

        #expect(await h.settled { h.cli.jobsStarted == 1 })
        #expect(await h.settled { source.hasVMAwaitingJob == true })

        let vm = try #require(h.cli.currentJobVM)
        h.cli.emitGuestLine(vm, "2026-12-08T10:00:00-0500 2026-12-08 15:00:00Z: Running job: build")
        #expect(await h.settled { source.hasVMAwaitingJob == false })
        h.cli.endJob(vm, code: 0)
        await h.service.stopRunner(id: runner.id)
    }
}
