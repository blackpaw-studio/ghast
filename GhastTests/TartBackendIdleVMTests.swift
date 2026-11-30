import Testing
import Foundation
@testable import Ghast

/// A VM that is registered and listening but has not started a job gives its slot back once
/// the demand that covered it is gone, after a grace period (the harness holds the grace wait
/// until a test lets it pass).
@Suite("TartBackend idle VMs")
@MainActor
struct TartBackendIdleVMTests {
    private let stamp = "2026-11-29T10:00:00-0500"

    private func startJob(_ h: TartHarness, _ vm: String) {
        h.cli.emitGuestLine(vm, "\(stamp) 2026-11-29 15:00:00Z: Running job: build")
    }

    private func settleQuietly() async {
        for _ in 0..<50 { await Task.yield() }
    }

    @Test("a registered VM whose demand is gone is deleted once the grace passes, leaving no row and a free slot")
    func reapsIdleVM() async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })

        h.demand.source(runner)?.emit(0)
        await settleQuietly()
        #expect(!h.log.all.contains("delete \(vm)"), "reaped before the grace passed")

        await h.idleGrace.release()
        #expect(await h.settled { h.log.all.contains("delete \(vm)") })
        #expect(h.log.all.contains("delete 1001 acme/ghast"))
        #expect(await h.settled { h.vms(runner)?.running == 0 && h.vms(runner)?.booting == 0 })
        #expect(await h.settled { h.leases.all().isEmpty })
        #expect(h.history.records(for: runner.id).isEmpty)
        #expect(h.lines.lines.contains("[vm 000001] No job is waiting for this VM any more; stopping it"))
        #expect(!h.sleeps.all.contains(.seconds(5)), "a reap is not a failure and must not back off")
        await settleQuietly()
        #expect(h.log.all.filter { $0.hasPrefix("clone ") }.count == 1)
        #expect(h.backend.isActive(id: runner.id))

        // The freed slot and a new demand boot a fresh VM.
        h.demand.source(runner)?.emit(1)
        #expect(await h.settled { h.cli.jobsStarted == 2 })
        await h.service.stopRunner(id: runner.id)
    }

    @Test("demand returning within the grace keeps the VM")
    func demandReturns() async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })

        h.demand.source(runner)?.emit(0)
        await settleQuietly()
        h.demand.source(runner)?.emit(1)
        await h.idleGrace.release()
        await settleQuietly()

        #expect(!h.log.all.contains("delete \(vm)"))
        #expect(h.vms(runner)?.running == 1)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("a VM that has started its job is never reaped, whatever the demand")
    func spareRunningJob() async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })
        startJob(h, vm)
        #expect(await h.settled { h.history.records(for: runner.id).first?.result == .running })

        h.demand.source(runner)?.emit(0)
        await h.idleGrace.release()
        await settleQuietly()

        #expect(!h.log.all.contains("delete \(vm)"))
        #expect(!h.log.all.contains { $0.hasPrefix("exec \(vm) pkill") })
        #expect(h.history.records(for: runner.id).first?.result == .running)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("when GitHub already gave the registration a job, deleting it fails and the VM stays", arguments: [true, false])
    func keepsBusyVM(refusedAsBusy: Bool) async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })

        // 422 is GitHub's answer for a runner that is running a job; any other failure also keeps the VM.
        if refusedAsBusy { h.api.busyDeleteIDs = [1001] } else { h.api.failingDeleteIDs = [1001] }
        h.demand.source(runner)?.emit(0)
        await h.idleGrace.release()
        #expect(await h.settled { h.log.all.contains("delete 1001 acme/ghast") })
        await settleQuietly()

        #expect(!h.log.all.contains("stop \(vm)"))
        #expect(!h.log.all.contains("delete \(vm)"))
        #expect(h.history.records(for: runner.id).first?.result == .waiting)
        // The job shows up in the guest stream; the VM runs it to the end.
        startJob(h, vm)
        h.cli.endJob(vm, code: 0)
        #expect(await h.settled { h.log.all.contains("delete \(vm)") })
        #expect(h.history.records(for: runner.id).first?.result == .unknown)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("only the VMs the demand no longer covers are reaped")
    func reapsOnlyTheExcess() async throws {
        let h = TartHarness(initialDemand: 2)
        defer { h.cleanup() }
        let runner = h.addRunner()
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 2 })

        // The first VM holds a job; the second is the idle one.
        let busy = h.vmName(runner, iteration: 1), idle = h.vmName(runner, iteration: 2)
        startJob(h, busy)
        h.demand.source(runner)?.emit(1)
        await h.idleGrace.release()
        #expect(await h.settled { h.log.all.contains("delete \(idle)") })
        await settleQuietly()

        #expect(h.log.all.filter { $0.hasPrefix("delete ghast-") } == ["delete \(idle)"])
        #expect(h.vms(runner)?.running == 1)
        await h.service.stopRunner(id: runner.id)
    }

    @Test("losing the job queue is a demand of zero: the idle VM is reaped after the grace")
    func queueLostReaps() async throws {
        let h = TartHarness()
        defer { h.cleanup() }
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.cli.jobsStarted == 1 })

        h.demand.source(runner)?.emitQueue(.heldElsewhere)
        await h.idleGrace.release()
        #expect(await h.settled { h.log.all.contains("delete \(vm)") })
        await h.service.stopRunner(id: runner.id)
    }

    @Test("demand gone while the VM is still setting up its guest: the countdown starts once the guest runs")
    func demandGoneDuringSetup() async throws {
        let h = TartHarness(cache: FakeLocalCache())
        defer { h.cleanup() }
        let gate = HoldGate()
        h.cli.routeGate = gate // the gateway lookup stalls after registration, before the guest runs
        let runner = h.addRunner()
        let vm = h.vmName(runner, iteration: 1)
        try await h.service.startRunner(id: runner.id)
        #expect(await h.settled { h.log.all.contains { $0.hasSuffix("/sbin/route -n get default") } })

        h.demand.source(runner)?.emit(0)
        await gate.open()
        #expect(await h.settled { h.cli.jobsStarted == 1 })
        await h.idleGrace.release()

        #expect(await h.settled { h.log.all.contains("delete \(vm)") })
        #expect(h.log.all.contains("delete 1001 acme/ghast"))
        await h.service.stopRunner(id: runner.id)
    }
}
