# 10. How gakudan could adopt tsuzuki

Date: 2026-12-23

## Status

Proposed. Nothing changes in gakudan with this ADR.

## Context

gakudan (agent orchestration) already runs a durable state machine for agent
runs: `gakudan_run_statem` with a checkpointer behaviour (its ADR 0003),
resume and interrupt (0004), recorded tool results and supervised resume
(0009), fork from checkpoint (0021), leasing (0023) and authenticated
snapshots (0027). tsuzuki generalises those decisions. The two should
converge, or there will be two subtly different durability models in one
stack.

## Decision

The mapping, for when gakudan wants it:

| gakudan | tsuzuki |
|---|---|
| `gakudan_run_statem` with a checkpointer | a `-behaviour(tsuzuki)` module, the run id as durable id |
| `run_snapshot()` (status, router state, turn, blackboard) | `State` and `Data` |
| step records (LLM calls) and tool results | `tsuzuki:effect/4`, the step and tool-step ids as effect names |
| `awaiting_human`, `interrupt/2`, `resume/2` | a state waiting for a `tsuzuki:send/2` event |
| run leasing and fencing | ADR 0005, unchanged in spirit |
| authenticated snapshots | ADR 0009, same scheme |
| fork from checkpoint | deferred here; the journal is the base for it |

Three things gakudan has that tsuzuki does not, and that must exist before
gakudan moves:

1. **A pluggable store.** gakudan's checkpointer is a behaviour with an ETS
   double for tests and an SQLite path. tsuzuki is Postgres through kura only.
2. **Fork.** gakudan forks a run at a step into a new run id.
3. **Effects in other processes.** gakudan's turn workers call the LLM and
   tools outside the run statem, in parallel. `tsuzuki:effect/4` runs in the
   instance process. gakudan needs either an effect API usable from a worker
   with the instance's scope, or to keep turn workers and send results back
   as durable events.

The order would be: tsuzuki grows the three, gakudan's run statem becomes a
tsuzuki module behind its existing public API, its checkpointer tables are
migrated or drained, and gakudan's own durability code is deleted.

## Consequences

- One durability model across the stack, if and when gakudan moves.
- tsuzuki's design must not take a decision that rules the three out:
  the store stays behind one module (`tsuzuki_store`), effect scope is data
  (not process state that only the instance can read), and the journal keeps
  enough to fork from.
