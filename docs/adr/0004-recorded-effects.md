# 4. Recorded effects and idempotency keys

Date: 2026-12-23

## Status

Proposed.

## Context

A transition that charges a card, then crashes before it commits, is handled
again after resume. Without help the card is charged twice. gakudan solved the
same problem for tool calls (its ADR 0009): the result is recorded by a
deterministic key, and a replay returns the record instead of calling again.

The window between "the effect happened" and "the result is recorded" cannot
be closed without the effect taking part in the same transaction. For an
external API it cannot. Temporal documents the same window for activities.

## Decision

Side effects go through

```erlang
Result = tsuzuki:effect(Name, Module, Function, Args).
```

inside a callback. It calls `Module:Function(Key, Args...)` with an
idempotency key prepended, and returns what it returns.

**The key** is the hex SHA-256 of the instance id, the sequence number the
transition will commit as, the identity of the event being handled, and
`Name`. The event identity is:

- the inbox row id for an event from `tsuzuki:send/2`;
- the timer kind, name and deadline for a timeout;
- `next` for an inserted event, which is always the head of the stored
  queue when it is handled;
- `init` or `enter` for those calls;
- a random value for a call or an `info` message, which are not delivered
  again after a crash (ADR 0001), so their effects must not match a later,
  different event at the same sequence number.

So a transition retried after a crash computes the same key, and a different
event at the same sequence number computes a different one.

**Recording.** Before calling, tsuzuki looks the key up in `tsuzuki_effects`.
If a result is recorded it is returned and the function is not called. If not,
the function is called and its result recorded at once, in its own
transaction, with `INSERT ... ON CONFLICT (key) DO NOTHING`. If another
process recorded the same key first (a fenced-out former owner, ADR 0005), the
recorded result is read back and returned, so both see the same result.

**Results are values.** An `{error, Reason}` returned by the function is a
result like any other and is recorded. An exception is not recorded: it
propagates, the instance crashes, and the transition is retried after the
lease lapses (ADR 0005), with the same key.

**A transition with an effect always commits**, even if it changes nothing
else, so the next transition gets a new sequence number and cannot see this
one's records.

`Name` must be unique within one callback call; a repeat crashes the instance
with `{tsuzuki, duplicate_effect, Name}`. `Module:Function` and `Args` are
passed by value, never as a fun.

## Consequences

- An effect whose result was recorded is never run again for that event.
- **At least once, not exactly once.** A crash after the effect and before
  its record runs it again on retry, with the same key. The receiving system
  must honour the key (most payment APIs take an idempotency key) or the
  effect must be idempotent by nature. The docs say so in those words.
- A fenced-out former owner may run an effect the new owner also runs. Same
  key, so the same protection applies.
- Effects run inside the `gen_statem` process, blocking it, like a
  synchronous call in a `gen_statem` callback. Long effects belong in a job
  queue (shigoto) with the instance waiting for a durable event.
- Renaming an effect in a deployment changes its key: a transition in flight
  across that deployment runs it again.
- Effect records are kept with the instance; pruning is deferred.
