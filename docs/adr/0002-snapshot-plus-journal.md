# 2. Snapshot plus journal, not event-sourced replay

Date: 2026-12-23

## Status

Proposed.

## Context

There are two ways to bring a durable process back after a restart.

**Event-sourced replay** (Temporal, Restate). Persist every input and every
effect result. On resume, run the handler code from the start again over the
recorded history; effects return their recorded results; the process arrives
at the state it had. The state is never stored. This requires the handler code
to be deterministic and unchanged: a deployment that changes a handler breaks
replay of every in-flight instance, which is why Temporal needs workflow
versioning APIs (`GetVersion`, patching) and replay tests. Replay cost grows
with history, so long-lived workflows need "continue-as-new".

**Snapshot** (gakudan's checkpointer, `durable_server`). Persist the state
after each transition. On resume, load it. Handler code is not re-executed for
the past, so it may change between deployments as long as the stored data can
be read (ADR 0008).

A `gen_statem` has its state explicitly as `State` and `Data` after every
event. That is exactly what a snapshot needs; there is nothing to recover by
replay that is not already in hand.

## Decision

Each transition commits, in one database transaction:

- the instance's new snapshot (state, data, pending timers, pending inserted
  events, whether the state enter call has run, the data version), replacing
  the previous one under a compare-and-set on its sequence number (ADR 0005);
- one append-only journal row: the sequence number, the event type, the
  event, and the state the transition led to;
- the consumption of the inbox row it handled, if any (ADR 0007).

Resume loads the snapshot. What is "replayed" is only what had not committed:
inbox events not yet consumed, timers not yet fired, inserted events not yet
handled, and a state enter call not yet run. Effects inside those
transitions return their recorded results (ADR 0004).

The journal is not read on resume. It is the audit trail, the debugging
history (`tsuzuki:journal/1`), and the base for a later fork-from-step (as
gakudan's ADR 0021).

## Consequences

- Handler code can change between deployments without breaking in-flight
  instances; only the data shape is versioned (ADR 0008).
- Resume cost is constant: one row read, whatever the history length.
- Storage per transition is a snapshot write plus a journal row. Large `Data`
  costs a large write per event. A host with big data keeps it elsewhere and
  stores a reference.
- The journal grows without bound. Retention is the host's call; pruning is
  deferred.
- No determinism rule for the user's code. Effects still go through
  `tsuzuki:effect/4` so that a transition retried after a crash does not
  repeat them.
