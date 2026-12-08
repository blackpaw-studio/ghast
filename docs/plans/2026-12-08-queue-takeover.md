# Plan: take over the job queue from another Mac

Spec: `docs/specs/2026-12-08-queue-takeover.md`. Prior spec: `docs/specs/2026-11-19-multi-host-queue.md`. Branch: `feat/queue-takeover`.

## Design summary

- **Channel.** `QueueTakeoverChannel` (`@MainActor` protocol) has three calls: `write(_:)`, `read(etag:)` and `delete()`. The production version is `GitHubVariableTakeoverChannel(scope:name:api:)`, built on three new `GitHubAPIServiceProtocol` methods. Tests use `FakeTakeoverChannel`.
- **Take Over reaching the source.** The path is UI → `RunnerService.takeOverQueue(id:)` → `TartBackend.takeOverQueue(id:)` → `entry.source.requestTakeover()`. `requestTakeover()` is a new `JobDemandSource` requirement. REST does nothing with it, and `FallbackDemandSource` forwards it only to an active scale-set source.
  - `ScaleSetDemandSource` stores a `takeoverWanted` flag and yields to an `AsyncStream<Void>` (`bufferingNewest(1)`). This wakes the 409 wait at once: the wait races `sleeper(conflictWait)` against that stream in a task group. Without this, a standby could wait up to 60 s before acting.
- **VM state into the source.** `DemandRunContext` gains `hasVMAwaitingJob: @MainActor () -> Bool`, read live. TartBackend passes `{ entry.vms.contains(where: \.isAwaitingJob) }`.
- **Failed note.** `DemandRunContext` gains `onTakeoverNote: @MainActor (QueueTakeoverNote) -> Void`. `QueueTakeoverNote` has two cases: `.noResponse` and `.askFailed(reason)`.
  - TartBackend stores the note on `OnDemandEntry` and publishes it as `OnDemandState.takeoverNote`.
  - It is cleared on every real status change: `queueChanged`, sleep, wake/resume and Stop teardown. That makes "until the next status change" literal.
- **Holder watch.** The listen loop moves into a task group next to `watchTakeover`. Whichever child finishes first wins, and the group cancels the other.
  - Today's ack-in-`Task{}` keeps ack-on-cancel intact.
  - `listen` returns `.yield` (the standby's idle yield) or `.takeover(requester)`.
  - For `.takeover`: `closeUncancelled(session)`, then `onLog("Handing the job queue to <requester>")`, then `onQueue(.released(.takeover))`, then `sleeper(handoffWindow)`, then back to `takeQueue`.
- **Plan decision: `QueueReleaseReason.takeover`.** This adds a new case where the spec says to reuse `.released(.handoff)`. Without it, TartBackend would also log "Handing the job queue back to the primary" and show "Handing the queue to the primary Mac…", which is wrong when a standby is the one asking.
  - It uses the same handoff window and maps to the same `OnDemandPhase.handingOff`.
  - It has no generic log line, because the source already logs the requester.
  - Its secondary line reads "Handing the queue to another Mac…".
  - The alternative is a reword of the existing handoff copy (see open question 5).

## Steps

### 1. Variable name and payload (pure)
- **New file:** `Ghast/Services/Demand/QueueTakeover.swift`.
- **`QueueTakeoverVariable.name(for runnerName:) -> String`.** Builds `GHAST_QUEUE_` + the name uppercased, with every character outside `[A-Z0-9_]` turned into `_`.
  - Above `maxLength` (100, see open question 1), the name is clipped to `maxLength − 9` and gets `_` plus the first 8 hex characters of the SHA-256 of the **full original** runner name (CryptoKit).
- **`QueueTakeoverRequest: Codable, Equatable`.** Fields: `v`, `requestId: UUID`, `requester: String`.
  - `static func parse(_ value: String) -> QueueTakeoverRequest?` returns nil for bad JSON or `v != 1`.
  - `encoded() -> String`.
- **New file:** `QueueTakeoverNote` (in `Ghast/Models/`), cases `.noResponse` and `.askFailed(reason: String)`, with a `text` property:
  - `Couldn't take over: the other Mac didn't respond. It may be asleep or running an older Ghast.`
  - `Couldn't ask the other Mac: <reason>`
- **Failing tests first:** `GhastTests/QueueTakeoverTests.swift`.
  - Sanitising (`mac-vm.1` → `GHAST_QUEUE_MAC_VM_1`).
  - Two 150-character names that differ only in the last character give different names, both ≤ max.
  - Short names get no hash.
  - Parse accepts v1, rejects v2, rejects garbage and rejects a missing `requestId`.
- **Verify:** `xcodegen && xcodebuild test -project Ghast.xcodeproj -scheme Ghast -only-testing:GhastTests/QueueTakeoverTests`.

### 2. GitHub Actions variables API and channel
- **`GitHubAPIService` plus `GitHubAPIServiceProtocol`:**
  - `fetchActionsVariable(scope:name:etag:) -> Conditional<String?>`. It sends GET `{scope.apiPathPrefix}/actions/variables/{name}` with `If-None-Match` through `executor.execute(_, accepting: [304, 404])`. 304 → `.notModified`. 404 → `.fresh(nil, etag: nil)`. 200 → `.fresh(value, etag)`.
  - `setActionsVariable(scope:name:value:)`. It sends PATCH, and on 404 sends POST. The org POST body adds `"visibility":"selected","selected_repository_ids":[]`.
  - `deleteActionsVariable(scope:name:)`. It sends DELETE and treats 404 as success.
- **Stubs:** add them to `MockGitHubAPIService` (GhastTests) and `FixtureGitHubAPIService` (a no-op, with read → `.fresh(nil, nil)`).
- **New file:** `Ghast/Services/Demand/QueueTakeoverChannel.swift`.
  - Protocol `QueueTakeoverChannel`, plus `enum TakeoverRead { case notModified; case value(String?, etag: String?) }`.
  - `GitHubVariableTakeoverChannel` implements it.
- **New file:** `GhastTests/Mocks/FakeTakeoverChannel.swift`. It records writes, reads (with the etag passed) and deletes, and takes scripted read results and errors.
- **Failing tests first** (`GitHubAPIServiceRequestTests`, with `FakeTransport`):
  - GET sends `If-None-Match`; 304 and 404 are mapped as above.
  - Repo PATCH → 404 → POST, with the body `{name,value}`.
  - Org POST body has `selected` and an empty id list.
  - DELETE 404 doesn't throw.
  - A 403 on write throws.
- **Verify:** `-only-testing:GhastTests/GitHubAPIServiceRequestTests`.

### 3. Types and plumbing (compile only; type additions, no behaviour)
- **`QueueTiming`:** `takeoverPollInterval = 15 s`, `takeoverRetryInterval = 2 s`, `takeoverTimeout = 2 min`.
- **`JobQueueStatus`:** new case `.takingOver`.
- **`QueueReleaseReason`:** new case `.takeover`.
- **`DemandRunContext`:** `hasVMAwaitingJob` (default `{ false }`) and `onTakeoverNote` (default no-op).
- **`JobDemandSource`:** `func requestTakeover()`. `RESTPollingDemandSource` implements it as a no-op. `FallbackDemandSource` forwards it to `active` only when that is the primary.
- **`ScaleSetDemandSource.init`:** gains `takeover: any QueueTakeoverChannel`.
- **`DemandSourceFactory.make`:** builds the GitHub channel from `api`, `runner.scope` and `QueueTakeoverVariable.name(for: runner.name)`.
- **Existing call sites to update:** `ScaleSetQueueTests.makeSource`, `ScaleSetDemandSourceTests`, `DemandSourceFactoryTests`, and `TartBackend.swift:~1197` (`unavailable`).
- **Exhaustive switches to update:**
  - `TartBackend.losesJobs`: `.takingOver` → true, because it doesn't hold the queue.
  - `queueLogLine` (step 6).
  - `OnDemandPhase.init`: `.takingOver` → new `.takingOver`, and `.released(.takeover)` → `.handingOff`.
- **Verify:** `xcodegen &&` a build, then `-only-testing:GhastTests/ScaleSetQueueTests` stays green.

### 4. Requester in `ScaleSetDemandSource.takeQueue`
- **State:** `takeoverWanted: Bool`, `pending: (id: UUID, deadline: Date)?`, and the wake stream.
- **`requestTakeover()`:** sets the flag and yields to the stream. It acts only while the last reported status is `.heldElsewhere`.
- **409 loop, when the flag is set and nothing is pending:**
  - `write(QueueTakeoverRequest(UUID, ownerName))`.
  - On success: `pending = (id, now + takeoverTimeout)` and `onQueue(.takingOver)`.
  - On a failure that isn't a cancellation: `onTakeoverNote(.askFailed(error.localizedDescription))` and the status stays `heldElsewhere`.
  - Either way the flag is cleared.
- **While `pending`:** the wait is `takeoverRetryInterval` (either role). Once `now ≥ deadline`:
  - `delete()`, then `onLog("The other Mac didn't hand over the job queue")`, `onQueue(.heldElsewhere)`, `onTakeoverNote(.noResponse)`.
  - Then back to the normal cadence (the streak counter keeps counting).
- **Session created with `pending`:** `delete()`, then `onLog("Took the job queue from another Mac")`, then `onQueue(.holding)`.
- **Abandon:**
  - `close()` (Stop, sleep, and Remove, which stops first) runs an uncancelled best-effort `delete()` when something is pending.
  - A non-cancellation error thrown out of `takeQueue` does the same before it rethrows.
  - Delete failures go to `Logger` only.
- **Failing tests first:** new file `GhastTests/ScaleSetTakeoverTests.swift` (`FakeClock`, `SleepRecorder`/`ManualSleeper`, `FakeTransport` 409s, `FakeTakeoverChannel`).
  - The request is written with `ownerName` and a v1 payload.
  - Sleeps after it are 2 s.
  - The variable is deleted once the session is created; the status order is `heldElsewhere, takingOver, holding`; the log line is present.
  - Timeout: clock past 2 min → delete, `heldElsewhere`, `.noResponse` note, next wait back to role cadence.
  - A 403 write → `.askFailed` note, no `takingOver`.
  - Cancelling or `close()` while pending deletes the variable.
  - A standby parked in a 60 s wait wakes on `requestTakeover()` without the sleeper finishing.
- **Verify:** `-only-testing:GhastTests/ScaleSetTakeoverTests`.

### 5. Holder watch in `listen`
- **Memory on the source (lives for the source's lifetime, never pruned):** `firstSeen: [UUID: Date]` and `settled: Set<UUID>` (acted on or dropped).
- **`watchTakeover(context)` loop:**
  - It ticks every `takeoverRetryInterval`, a local check only.
  - It reads the channel when `takeoverPollInterval` has passed since the last read, sending the last ETag.
  - 304 keeps the current candidate. 404 / nil clears it. A value is `parse`d.
  - A candidate is ignored when it is nil, from `requester == ownerName`, or already in `settled`. Otherwise `firstSeen[id]` is recorded if new.
  - If `now − firstSeen > takeoverTimeout`: insert into `settled` (stale) and drop it.
  - Else if `!context.hasVMAwaitingJob()`: insert into `settled` and return the requester. The requester is clipped to 100 characters with control characters stripped, because it is untrusted text going into the log.
  - Otherwise it keeps ticking, so the release happens within 2 s of the last awaiting VM going.
- **Read failures:** one `Logger.notice` per failure streak, reset on success. The failure is never thrown.
- **Failing tests first** (same suite):
  - A new request → session DELETE, the log line naming the requester, `.released(.takeover)`, a 30 s handoff sleep, then a new session create.
  - Ignored: own name, bad payload, v2, an id already acted on (seen again after re-taking the queue), and a request first seen more than 2 min ago that is still present.
  - `hasVMAwaitingJob` true for 3 ticks then false → release only after it turns false.
  - Reads are 15 s apart by `FakeClock`; the second read carries the first reply's ETag.
  - Read errors ×3 → one log entry and listening continues.
  - The existing standby idle yield still works (regression).
- **Verify:** `-only-testing:GhastTests/ScaleSetTakeoverTests -only-testing:GhastTests/ScaleSetQueueTests -only-testing:GhastTests/ScaleSetDemandSourceTests`.

### 6. TartBackend wiring and note lifetime
- **`runDemand`'s context:** `hasVMAwaitingJob` and `onTakeoverNote` (set `entry.takeoverNote` and publish).
- **`func takeOverQueue(id:)`:** guards on entry exists, `queue == .heldElsewhere`, not stop-requested, not asleep. Then it calls `entry.source.requestTakeover()`.
- **`queueChanged`:** clears `takeoverNote` on every change it applies. `systemWillSleep`, `resume` and the Stop path clear it too.
- **Log lines:** `queueLogLine(from:to:)` returns nil when `from == .takingOver`, because the source logs the outcome. `.takingOver` itself and `.released(.takeover)` get no generic line.
- **`OnDemandState`:** gains `takeoverNote: QueueTakeoverNote?`.
- **Failing tests first** (`TartBackendQueueTests`, using the suite's fake demand source):
  - `takeOverQueue` reaches `requestTakeover` only while `heldElsewhere`.
  - A note set while `heldElsewhere` survives a re-report of the same status and is cleared by the next real change.
  - `hasVMAwaitingJob` reflects a VM registered and awaiting a job.
  - No "Took the job queue" or "Another Mac has the job queue" line after `takingOver`.
  - Sleep while `takingOver` → `source.close()` was called.
- **Verify:** `-only-testing:GhastTests/TartBackendQueueTests -only-testing:GhastTests/TartBackendSleepTests -only-testing:GhastTests/TartBackendStopTests`.

### 7. Display status, menu bar, service action
- **`OnDemandPhase.takingOver`:**
  - Title: `Taking over the job queue…`.
  - Secondary line: `Waiting for the other Mac to hand over the queue`.
  - Sidebar subtitle: the title.
  - `showsProgress` true.
  - Dot: falls through to the hollow `.onDemand` (connecting) style in `StatusDot`, and `.hollow` in `MenuBarMenuModel.dot`.
  - Menu badge: `Taking over`.
- **`MenuBarSubmenuItem.takeOver(isEnabled:)`:** added for `.onDemand(.standingBy)` (enabled) and `.onDemand(.takingOver)` (disabled). Never added for `.waitingForJobs(.noQueue)`.
- **Menu bar actions:** `MenuBarAction.takeOver(runnerID:)`; `MenuBarController` renders "Take Over" and dispatches it to `RunnerService.takeOverQueue(id:)`, which forwards to `tart`.
- **Failing tests first:**
  - `RunnerDisplayStatusTests`: `.takingOver` → phase, title and progress; `.released(.takeover)` → `handingOff`.
  - `MenuBarMenuModelTests`: the submenu has Take Over when standing by, disabled while taking over, and absent for noQueue, holding and running.
- **Verify:** `-only-testing:GhastTests/RunnerDisplayStatusTests -only-testing:GhastTests/MenuBarMenuModelTests`.

### 8. Detail header button and note (UI; snapshot-verified, TDD exception)
- **`RunnerDetailViews`:** passes a **Take Over** button into `RunnerStatusHeader`'s `actions` when the status is `.onDemand(.standingBy)`, and disabled for `.onDemand(.takingOver)`. It wires the button through the existing focus actions struct to `RunnerService.takeOverQueue`.
- **Note:** shows `OnDemandState.takeoverNote?.text` as one secondary-style line under the header's secondary line.
- **`FocusMainSnapshotTests`:**
  - New `vmTakingOver`: `onDemand(fixture, queue: .takingOver)`, standby role.
  - New `vmTakeoverFailed`: `queue: .heldElsewhere` plus `takeoverNote: .noResponse`.
  - `vmStandingBy` is re-recorded with the button.
  - The `onDemand` helper gains a `takeoverNote:` parameter.
- **Record:** `TEST_RUNNER_SNAPSHOT_RECORD_MODE=true xcodebuild test -project Ghast.xcodeproj -scheme Ghast -only-testing:GhastTests/FocusMainSnapshotTests`. Then re-run without the variable until green, and commit the PNGs in `GhastTests/__Snapshots__/`. Inspect the new PNGs in light and dark.

### 9. Integration gate and docs
- **Full suite:** `heavy xcodebuild test -project Ghast.xcodeproj -scheme Ghast`, run in the background. Check the load first; under load, defer to the merge gate.
- **CLAUDE.md "Job queue (multi-host)" bullet.** Add:
  - Take Over and the `GHAST_QUEUE_<RUNNER>` variable: sanitising, clip plus hash, repo or org `selected` with no repos, and the v1 payload.
  - The `QueueTakeoverChannel` / `GitHubVariableTakeoverChannel` injection.
  - The `takingOver` status with the 2 s retry, the 2 min timeout and the note.
  - The holder: 15 s ETag poll, the memory of acted-on ids, waiting on `isAwaitingJob`, `.released(.takeover)` going through the handoff window.
  - Abandon on Stop, sleep and Remove.
  - REST has no takeover.
  - The known limit: dead, asleep or old holders.
- **Also:** add `vmTakingOver` and `vmTakeoverFailed` to the snapshot list in CLAUDE.md.

## Risks
- **Cancelling `listen` mid-`acquire`.** Release can land between acquire and ack. Ack still runs (the existing `Task{}`), and acquired jobs belong to the scale set, not the session. The new holder should see them through `totalAssignedJobs`. Covered by the regression run in step 5.
- **Collisions.** Names that sanitise to the same string without clipping (`mac-vm` vs `mac_vm` in one repo) share a variable. The spec hashes only clipped names. This is accepted; flag it if it matters.
- **Untrusted variable contents.** Anyone with repo or org write can set the variable and make a holder hand off (an annoyance, not a privilege gain). The requester string is clipped and stripped before it is logged.
- **Org variables need `admin:org`.** A token without it fails on write. That surfaces as `askFailed`, which is acceptable.
- **API calls.** The holder adds one call per 15 s per held runner, and a 304 doesn't count against the primary rate limit for authenticated conditional requests.

## Open questions (my default in brackets)
1. **GitHub's variable-name length limit.** The docs list the allowed characters (letters, digits, `_`, no `GITHUB_` prefix, no leading digit) but no maximum length. [Cap at 100. The orchestrator confirms with one manual POST of a 255-character name to a scratch repo before merge. That is outward-facing, so it needs Evan's OK.]
2. **Does org POST with `visibility: selected` and `selected_repository_ids: []` work?** [Assume yes. If it 422s, fall back to `private` and update the spec, since private repos' workflows could then read it.]
3. **Do `GET /actions/variables/{name}` replies carry an ETag that 304s on match?** [Assume yes. If not, the reply is a plain 200 every 15 s and behaviour is unchanged.] Step 2's tests pin the parsing only.
4. **Holder poll failures:** runner log or `Logger`? [`Logger`. The spec says "logged … and otherwise ignored", and the runner log stays readable.]
5. **Adding `QueueReleaseReason.takeover` (design summary).** [Add it. The alternative is rewording the existing handoff copy.]

Sources: [GitHub Docs: Variables reference](https://docs.github.com/en/actions/reference/workflows-and-actions/variables), [GitHub Docs: Store information in variables](https://docs.github.com/en/actions/learn-github-actions/variables)

## Orchestrator decisions (2026-12-08)
1. Variable-name cap: 64 characters (conservative; no live probe). Clip to 55 + `_` + 8 hex.
2. Org visibility `selected` with no repos: keep; if GitHub 422s in real use, it surfaces as `askFailed` and becomes a follow-up.
3. ETag: implement as planned; behaviour is correct either way.
4. Holder poll failures go to `Logger`, not the runner log.
5. Add `QueueReleaseReason.takeover` (spec updated to match).
