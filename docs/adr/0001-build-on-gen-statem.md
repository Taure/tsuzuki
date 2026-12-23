# 1. Build on gen_statem, not a new state machine

Date: 2026-12-23

## Status

Proposed.

## Context

A long-running business process (an approval that waits a day for a human, a
payment that must not be taken twice) is a state machine. OTP already has one,
`gen_statem`, and Erlang developers know its callback shape, its return tuples
and its actions. What it does not have is durability: a node restart loses the
state, the timers and the events in flight.

The durable-execution engines (Temporal, Restate, DBOS) solve this with their
own workflow model and SDKs. None of them has a BEAM SDK. The BEAM libraries
that exist are Elixir only: `durable_server` (a GenServer or `gen_statem`
whose state is synced to object storage), `durable_object` (an Ash-style DSL
over Ecto with alarms) and `journey` (a computation graph).

`gakudan` already has a durable state machine of its own for agent runs
(checkpointer, resume, recorded tool results, leases; its ADRs 0003, 0004,
0009, 0021, 0023 and 0027). It is specific to agent runs.

A new engine with its own vocabulary would mean a second state-machine model
to learn, and existing `gen_statem` code could not move onto it.

## Decision

tsuzuki is not a new state-machine engine. Each instance is an OTP
`gen_statem` process. tsuzuki's own module (`tsuzuki_instance`) is the
`gen_statem` callback module, and it wraps the user's module, which declares
`-behaviour(tsuzuki)` and keeps `gen_statem`'s shape:

- `callback_mode/0` returns `state_functions` or `handle_event_function`,
  optionally with `state_enter`.
- `init/1` returns `{ok, State, Data}` or `{ok, State, Data, Actions}` (or
  `{stop, Reason}` / `ignore`).
- `StateName/3` or `handle_event/4` return the same tuples: `next_state`,
  `keep_state`, `keep_state_and_data`, `repeat_state`,
  `repeat_state_and_data`, `stop`, `stop_and_reply`.
- Actions are `gen_statem`'s: `postpone`, `{reply, From, Reply}`,
  `hibernate`, `{state_timeout, ...}`, `{timeout, ...}`,
  `{{timeout, Name}, ...}`, `{next_event, Type, Content}`.
- Event types are `gen_statem`'s: `cast`, `{call, From}`, `info`,
  `state_timeout`, `timeout`, `{timeout, Name}`, `internal`, `enter`.

tsuzuki adds only what `gen_statem` lacks:

1. a journal written before a transition's actions take effect (ADR 0003);
2. resume from the journal on `init` (ADR 0002);
3. recorded effects with idempotency keys (ADR 0004);
4. ownership leases, so one instance runs on one node (ADR 0005);
5. durable timers (ADR 0006);
6. lookup and start by a durable id, and durable events (ADR 0007).

The wrapper calls the user's callback, persists what the result changes, and
only then returns the result to `gen_statem`, which executes the actions as
it always does. Timers, postponing, state enter calls and replies are
`gen_statem`'s own machinery; tsuzuki records them, it does not reimplement
them.

Porting an existing `gen_statem` means: change the behaviour line, start it
with `tsuzuki:start/3` instead of `gen_statem:start_link/3`, send it events
with `tsuzuki:send/2` or `tsuzuki:call/2`, and wrap side effects in
`tsuzuki:effect/4`.

### What is durable and what is not

| `gen_statem` feature | Under tsuzuki |
|---|---|
| State and data | Durable. Persisted with every transition. |
| `state_timeout` | Durable. The absolute deadline is stored and re-armed on resume (ADR 0006). |
| Generic timeouts `{timeout, Name}` | Durable, as above. |
| Event timeout `timeout` | Durable, as above; any event cancels it, as in `gen_statem`. |
| State enter calls | Durable. A transition whose enter call had not committed runs the enter call on resume, with the old state it would have had. A committed enter call is not repeated. |
| `{next_event, Type, Content}` | Durable. Pending inserted events are stored and inserted again on resume, in order. |
| `postpone` of an event from `tsuzuki:send/2` | Durable. The event stays unconsumed in the inbox until a transition consumes it, so after a restart it is delivered again. |
| `postpone` of a call, an `info` message or a timeout | In memory only. A call's caller is gone after a restart anyway; an `info` message was never durable; a postponed timeout fires again on resume because it is still stored. |
| `postpone` of an inserted event | Not supported: the instance crashes with `{tsuzuki, postpone_inserted_event}`, because its place in the stored queue would be lost. |
| `{reply, From, Reply}` | Executed after the commit, so a caller never sees a reply for a transition that is not durable. After a restart `From` is dead, and a reply to it goes nowhere, as `gen_statem` does with a dead caller. |
| `{call, From}` events | Not a durable input: a call lost in a crash before its transition committed is lost, and the caller gets an exit, as with `gen_statem`. |
| `info` events | Not a durable input, as above. A transition they cause is durable. |
| `hibernate` | Passed through. |
| `stop`, `stop_and_reply` | Durable and final: the instance is marked `done` (reason `normal`) or `failed` (any other reason) and is never resumed. |
| A crash (exception) | Not a stop. The instance is resumed from its last commit (ADR 0005). |
| `change_callback_module`, `push_callback_module`, `pop_callback_module` | Not supported: they would change the module the journal names. Using one crashes the instance with `{tsuzuki, unsupported_action, Action}`. |
| `code_change/4` | Used for data versions across deployments (ADR 0008). |
| `format_status/1`, `terminate/3` | Called if exported, as `gen_statem` would. |

## Consequences

- One state-machine model on the BEAM. Every `gen_statem` tutorial and
  every OTP design principle still applies.
- The user module is testable without tsuzuki: called directly, it is a
  plain set of functions with `gen_statem` returns.
- The wrapper has to understand every `gen_statem` return form and action to
  persist what it changes. A `gen_statem` feature added in a later OTP needs a
  matching change here before it can be used.
- Some `gen_statem` behaviour cannot be made durable (replies after a
  restart, non-durable inputs). It is listed above and in the API docs, not
  silently dropped.
