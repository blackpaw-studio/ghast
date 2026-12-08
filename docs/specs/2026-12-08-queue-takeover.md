# Take over the job queue from another Mac

## Problem
When two Macs run a VM runner of the same name, the one that holds the job queue keeps it (see `2026-11-19-multi-host-queue.md`). A Primary holder never lets go, and a Standby holder lets go only after 5 min idle. The Mac you're sitting at has no way to say "send the jobs here now".

GitHub doesn't help: a 409 on session create carries no session id, and there's no API to list or delete another client's session. So a takeover has to be cooperative: this Mac asks, and the holder (still running Ghast) lets go.

## Goal
- A **Take Over** action on a VM runner that another Mac holds the queue for. Within about a minute this Mac holds the queue and the other Mac stands by.
- **One-shot:** queue roles don't change. After a takeover, a Standby taker still hands the queue back after 5 min idle, as it does today. A Primary taker keeps the queue.
- Scope: a live holder running a Ghast that has this feature. A crashed, asleep or old-version holder can't be asked. The request times out and the UI says so.

## Channel: a GitHub Actions variable
- Name: `GHAST_QUEUE_<RUNNER>`. `<RUNNER>` is the runner name uppercased, with every character outside `[A-Z0-9_]` turned into `_`. When the name is too long for GitHub's variable name limit, the name is clipped and a short hash of the full runner name is appended, so different runners never share a variable.
- Location: the runner's repo (`/repos/{owner}/{repo}/actions/variables`) or org (`/orgs/{org}/actions/variables`, visibility `selected` with no repos, so no workflow can read it). The existing `repo` and `admin:org` scopes cover both.
- Value: JSON `{"v":1,"requestId":"<UUID>","requester":"<computer name>"}`. The holder ignores a value that doesn't parse, has the wrong version, or names its own computer name as requester.
- **Requester:** creates or overwrites the variable, then deletes it once it holds the queue or after the takeover timeout.
- **Holder:** while it holds the queue, it reads the variable every `QueueTiming.takeoverPollInterval` (15 s), sending the ETag when it has one.

## Behaviour
1. **Take Over** (requester, only while the status is `heldElsewhere`): writes the request and switches the status to `takingOver`. While `takingOver`, a 409 is retried every `takeoverRetryInterval` (2 s) for either role, instead of the normal cadence.
   - Got the queue: deletes the variable, logs `Took the job queue from another Mac`, and the status becomes `holding`.
   - No queue after `takeoverTimeout` (2 min): deletes the variable, logs `The other Mac didn't hand over the job queue`, and goes back to `heldElsewhere` with normal retries. The UI shows a one-line note (`Couldn't take over: the other Mac didn't respond. It may be asleep or running an older Ghast.`) until the next status change.
   - Stop, sleep or Remove during `takingOver`: abandons the takeover and deletes the variable (best effort).
2. **Holder** sees a new `requestId` (one it hasn't acted on, judged by its own memory rather than timestamps, so clocks don't matter):
   - If no VM is waiting for a job (`VMRun.isAwaitingJob` is false for every VM), it releases at once.
   - Otherwise it releases as soon as none is. VMs that are running jobs are left alone, as on sleep.
   - Release means: delete the session, log `Handing the job queue to <requester>`, then report `.released(.takeover)` and wait the same 30 s handoff window as `.released(.handoff)`, after which normal 409 retries resume.
   - A request seen more than `takeoverTimeout` after the holder first saw it is dropped (stale variable).
3. **Errors:** a failed write (403, network) shows the note `Couldn't ask the other Mac: <reason>` and stays `heldElsewhere`. A failed holder poll is logged once per failure streak and otherwise ignored. A 404 means no request.
4. **REST fallback** (`noQueue`): Take Over isn't offered.

## UI
- **Take Over button** where the queue state shows `Standing by · another Mac has the queue`: in the detail header and in that runner's menu bar submenu. Disabled while `takingOver`.
- **Status `takingOver`:** `Taking over the job queue…` in the header, sidebar and menu bar. It uses the connecting dot style.
- **Snapshots:** new detail states `vmTakingOver` and `vmTakeoverFailed` (the note). `vmStandingBy` is updated to show the button.

## Out of scope
- Taking the queue from a dead, asleep or old-version holder.
- Sticky role changes, or remote role changes.
- Bonjour/LAN signalling.

## Tests
Unit tests with fake transport, clock and sleeper:
- variable name sanitising and clipping, including two long names that differ only at the end
- the request is written, the fast retry runs, and the variable is deleted once the queue is held
- timeout → variable deleted, `heldElsewhere` plus the failed note
- holder: a new request releases with the handoff; a request it has already seen, its own name, a bad payload and a stale request are ignored
- holder waits while a VM is awaiting a job, then releases
- the poll interval and ETag are sent
- Stop or sleep during `takingOver` deletes the variable
- REST fallback offers no takeover
