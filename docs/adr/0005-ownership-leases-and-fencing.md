# 5. Ownership: leases for liveness, compare-and-set for safety

Date: 2026-12-23

## Status

Proposed.

## Context

Several nodes share one database. An instance must run on one node at a time,
and an instance on a node that died must move to another. gakudan's ADR 0023
does this for agent runs with a lease (owner, expiry), a heartbeat and a claim
sweep with `FOR UPDATE SKIP LOCKED`, and fences a slow owner by making the
snapshot write conditional on ownership. It does this without distributed
Erlang, and so does tsuzuki: nodes share only the database.

A lease alone cannot guarantee a single writer: a paused owner wakes up after
its lease expired and was taken. The guarantee has to come from the write.

## Decision

**Owner id.** Each node gets `node()` plus a random per-boot token, so a
restarted node never matches a lease from before its crash.

**Lease.** `owner_id` and `lease_expires_at` (milliseconds since the epoch,
writer's clock) on the instance row. Every commit extends the lease. A node
agent, `tsuzuki_node`, renews the leases of all instances running locally in
one `UPDATE` every sweep interval, and learns from the row count which it has
lost.

**Fencing.** Every commit is `UPDATE ... WHERE id = Id AND owner_id = Me AND
seq = S` (ADR 0003). The sequence number makes it a compare-and-set: even an
owner that still holds the lease cannot commit over a transition it has not
seen. Zero rows: the instance stops at once, writes nothing, and executes no
action of that transition. The lease decides who may try; the
compare-and-set decides who succeeds. Clock skew between nodes can only cause
an early takeover (a liveness cost), never two committed histories.

**Claim.** An instance is claimable when its status is `running` and its
owner is null or its lease has expired. `tsuzuki_node` selects candidates,
then claims each with its own compare-and-set `UPDATE ... SET owner_id = Me
WHERE id = Id AND (owner_id IS NULL OR lease_expires_at < Now)`. Postgres
re-checks the condition after a concurrent update, so two claimers of one row
get one winner. The winner starts the instance locally, which resumes it.

**Crashes.** Instances are `temporary` children of a `simple_one_for_one`
supervisor. A crashed instance is not restarted at once: its lease is not
renewed (it is no longer running locally), expires after the TTL, and the
next sweep on any node claims and resumes it. That is the retry back-off, and
it keeps a crashing instance from exhausting a supervisor's restart intensity
and taking its siblings down. A poison event retries every TTL; a retry limit
is deferred.

**Shutdown.** On a clean shutdown an instance clears its owner, so another
node can claim it at once rather than after the TTL.

**Defaults.** TTL 30 s, sweep every 2 s, 100 claims per sweep. Failover takes
at most TTL plus one sweep.

## Consequences

- One committed history per instance, whatever the clocks and the pauses.
- A node that dies is replaced within one TTL, with no cluster membership,
  no distributed Erlang and no coordinator.
- During the overlap a fenced owner may still be running a callback. Its
  effects use the same keys as the new owner's (ADR 0004); its actions never
  run because its commit fails.
- A sweep is a few indexed queries per node every interval, whatever the
  number of instances.
