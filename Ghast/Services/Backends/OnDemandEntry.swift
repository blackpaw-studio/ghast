import Foundation

/// One started VM runner: its demand source and loop, and the VMs it runs (at most two),
/// each for one job.
@MainActor
final class OnDemandEntry {
    let runnerID: String
    let since: Date
    let source: any JobDemandSource
    var demandTask: Task<Void, Never>?
    /// The last demand the source reported, lowered by one for each job that ended until
    /// the source reports again.
    var demand = 0
    /// Whether this Mac holds the scale set's job queue, as the source last reported.
    var queue = JobQueueStatus.connecting
    /// Why the last Take Over didn't happen; cleared at the next queue status change.
    var takeoverNote: QueueTakeoverNote?
    /// Since when there has been no demand and no VM; nil while busy. A standby uses it to
    /// decide when to give the queue up.
    var idleSince: Date?
    var vms: [VMRun] = []
    /// A wanted VM found the 2-VM budget full; no new VM boots until a re-check or a Ghast
    /// VM exit clears this.
    var isWaitingForSlot = false
    var slotRecheck: Task<Void, Never>?
    /// Counts down the grace period before idle VMs the demand no longer covers are reaped;
    /// nil while every VM is covered.
    var idleReaper: Task<Void, Never>?
    /// The image pull and runner package, shared by VMs that boot together.
    var preparation: Task<String, any Error>?
    var isPulling = false
    var isStopRequested = false
    /// Set once teardown has begun (Stop, or a failure), so it runs once.
    var isShuttingDown = false
    /// The Mac is asleep: the demand source is closed and its loop stopped until wake. VMs
    /// are not touched.
    var isAsleep = false
    /// The source's session deletion started at sleep; wake waits for it so it cannot delete
    /// the session the wake opens.
    var sleepRelease: Task<Void, Never>?
    /// Consecutive VM runs that failed with a transient error; sets the backoff.
    var vmFailures = 0
    /// A boot was refused because isolation is on and the helper isn't ready. Stays set (with
    /// its log line and error state) until a boot passes the gate.
    var isolationNotReady = false
    /// A refused runner boots nothing until something may have changed: a new demand report or
    /// a status change. Cleared again when a boot is refused.
    var mayRecheckIsolation = true
    /// The outdated-helper line is logged once per started runner.
    var hasLoggedOutdatedHelper = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    init(runnerID: String, since: Date, source: any JobDemandSource) {
        self.runnerID = runnerID
        self.since = since
        self.source = source
    }

    var state: OnDemandState {
        OnDemandState(
            since: since,
            booting: vms.count { $0.phase == .booting },
            running: vms.count { $0.phase == .running },
            isWaitingForSlot: isWaitingForSlot,
            liveVMs: vms.filter(\.isReachable).map(\.clone),
            queue: queue,
            needsIsolationSetup: isolationNotReady,
            takeoverNote: takeoverNote
        )
    }

    /// A registered VM is waiting for its job: a holder doesn't hand the queue over meanwhile.
    var hasVMAwaitingJob: Bool { vms.contains(where: \.isAwaitingJob) }

    /// No VM boots until the isolation gate may be tried again.
    var isBlockedOnIsolation: Bool { isolationNotReady && !mayRecheckIsolation }

    /// The registered VMs that have not started a job and that the demand does not cover:
    /// the demand counts every wanted job, running or not, so what exceeds it is idle. Newest
    /// first to go.
    var uncoveredIdleVMs: [VMRun] {
        let excess = vms.count { $0.holdsWantedJob } - demand
        guard excess > 0 else { return [] }
        return Array(vms.filter(\.isAwaitingJob).suffix(excess))
    }
}

/// One VM for one job: from the boot decision to the VM's deletion.
@MainActor
final class VMRun {
    enum Phase { case booting, running, cleaningUp }

    /// Six hex digits: the clone's suffix, the JIT runner's suffix and the log prefix.
    let id: String
    /// Booting covers everything before the guest job starts, including a retry's backoff.
    var phase = Phase.booting
    let clone: String
    /// The image this VM was started from, captured at launch: a later edit of the runner's
    /// image doesn't change what this VM pulls, clones or boots.
    let image: String
    var task: Task<Void, Never>?
    var cli: (any TartCLI)?
    /// True from the budget reservation until cleanup, while the clone counts against it.
    var holdsSlot = false
    var vmProcess: (any RunnerProcessHandle)?
    var vmProcessExited = false
    var guest: GuestRun?
    var jitRunnerID: Int?
    /// `tart clone` finished: from here there is a VM to stop and delete.
    var isCloned = false
    /// Passed the demand check before registering: this VM is taking one of the wanted jobs.
    var hasClaimedJob = false
    /// The guest answered its readiness probe; cleared when cleanup starts.
    var isReachable = false
    /// When the VM passed the isolation gate and so began to take a job; the start time of its
    /// job-history row. Nil before then.
    var historyStartedAt: Date?
    /// What this VM's guest stream has shown of its job. Replaced when the guest command starts.
    var tracker = GuestJobTracker()
    /// This VM's registration with the local cache, unregistered at cleanup.
    var cacheRegistration: (id: String, cache: any LocalCacheServing)?
    /// Torn down because no job was waiting for it: its end is not a failure and leaves no row.
    var isReaped = false

    init(id: String, clone: String, image: String) {
        self.id = id
        self.clone = clone
        self.image = image
    }

    /// Marks this VM's lines in the runner's shared log: `[vm a1b2c3] `.
    var logPrefix: String { "[vm \(id)] " }

    /// Registered and its guest running, but no job has started in it.
    var isAwaitingJob: Bool {
        hasClaimedJob && !isReaped && phase == .running && guest != nil && tracker.snapshot.jobName == nil
    }

    /// Takes one of the wanted jobs: registered and either waiting for its job or still running it.
    var holdsWantedJob: Bool {
        hasClaimedJob && !isReaped && phase != .cleaningUp && tracker.snapshot.result == nil
    }
}

/// The guest command in flight: its process and whoever awaits its exit status.
struct GuestRun {
    let token: UUID
    let process: any RunnerProcessHandle
    let continuation: CheckedContinuation<Int32, Never>
}
