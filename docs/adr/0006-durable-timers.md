# 6. Durable timers

Date: 2026-12-23

## Status

Proposed.

## Context

An approval that expires after two days must expire even if every node
restarted in between. `gen_statem` timers live in the process and die with it.

Two places could own a durable deadline:

1. **A shigoto job** scheduled at the deadline, inserted in the same kura
   transaction as the transition (shigoto joins kura transactions). When it
   runs, it wakes the instance.
2. **The snapshot itself**, with the deadline re-armed as a `gen_statem`
   timer when the instance is resumed.

## Decision

Timers are part of the snapshot (option 2). The wrapper keeps the timers
`gen_statem` is running, by kind, as absolute deadlines on the system clock:

- `state_timeout`: set by the action, cleared by a state change, by
  `{state_timeout, cancel}` and when it fires;
- `{timeout, Name}`: set, cleared by cancel and when it fires;
- `timeout` (event timeout): set, cleared by any event and when it fires.

`update` changes the stored message; `infinity` clears it, as it does in
`gen_statem`. The user's action is passed to `gen_statem` unchanged, so a
running instance's timers are `gen_statem`'s own.

On resume, every stored timer is armed again with its remaining time (zero if
overdue) as an action of `init/1`. An overdue timer fires at once after the
resume.

A timer firing is an event like any other: its transition commits with the
timer cleared, so it fires once. A crash before that commit leaves it stored,
and it fires again after the resume, with the same effect keys (ADR 0004).

Instances are resident while running: a waiting instance is a hibernating
process that holds its lease, and after a node dies, the claim sweep (ADR
0005) resumes it on another node, which re-arms its timers. No separate
scheduler is needed for that.

### Why not shigoto

- A second source of truth. The deadline would exist as a job row and as the
  instance's state; a cancelled or replaced timer needs the job cancelled too,
  or a stale wake-up handled. With the snapshot, cancelling is a field.
- The sweep that reclaims instances from dead nodes is needed anyway (ADR
  0005). With resident instances it already brings back every timer.
- Every host would have to run shigoto's tables, queues and worker config
  only for tsuzuki's timers.

shigoto becomes the right tool when instances are passivated: an instance
that waits two days releases its process and lease, and something must start
it at the deadline. That needs either a `wake_at` column covered by the claim
sweep, or a shigoto job. The choice is deferred with passivation.

## Consequences

- A timer survives restarts and node loss, fires once per commit, and needs
  no scheduler.
- Precision while running is `gen_statem`'s. After a node loss it is the
  failover time (at most TTL plus one sweep).
- Deadlines are on the system clock of the node that set them; a clock jump
  moves them. Resumed timers are re-armed relative to the resuming node's
  clock.
- Every waiting instance holds a process and a lease until passivation lands.
  Hibernated `gen_statem` processes are cheap, and renewal is one `UPDATE`
  per node per sweep, but a million idle instances want passivation.
