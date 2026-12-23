# 7. Events by durable id: start, lookup and the inbox

Date: 2026-12-23

## Status

Proposed.

## Context

An approval arrives the next day through an HTTP request, on whichever node
the load balancer picked. The instance may be running on another node, on
this one, or nowhere (its node died and the sweep has not claimed it yet).
The sender knows only the durable id. Without distributed Erlang there is no
way to message a process on another node.

## Decision

**Start.** `tsuzuki:start(Id, Module, Args)` starts an instance on this node
and commits its first transition (`init/1`, sequence 1) with this node as
owner. It fails with `{error, already_started}` when the id exists. Two
concurrent starts of one id both run `init/1`; one insert wins. Effects in
`init/1` use the same keys in both (ADR 0004).

**Local registry.** Running instances register under their id in
`tsuzuki_registry` (a `via` module on ETS with monitors), so ids never become
atoms. `tsuzuki:whereis(Id)` returns the local pid or `undefined`.

**Durable events.** `tsuzuki:send(Id, Event)` inserts a row into
`tsuzuki_inbox` in a transaction that checks the instance exists and is
`running`, and returns `ok` once it is committed: from then on the event will
be handled. Then it wakes the instance:

- running on this node: a message makes it read its pending inbox rows;
- claimable (no owner, or lease expired): this node claims it and starts it,
  and it reads its inbox on resume;
- owned by another node: that node's `tsuzuki_node` finds pending inbox rows
  for its local instances on its next sweep and wakes them.

The instance delivers pending rows in id order as `cast` events. A row is
consumed by the commit of the transition that handled it (ADR 0003), so a
crash before that commit delivers it again. A postponed row stays pending and
is delivered again after a restart (ADR 0001). `send/2` returns
`{error, not_found}` for an unknown id and `{error, stopped}` for an instance
that is `done` or `failed`.

**Calls.** `tsuzuki:call(Id, Request)` is `gen_statem:call/2` to the local
instance, claiming and starting it here if it is claimable. It is not
durable (ADR 0001); the reply is sent after the transition commits. An
instance owned by another node answers `{error, {owned_elsewhere, Owner}}`
rather than routing across nodes.

**Reading.** `tsuzuki:get(Id)` reads the committed state, data, status and
sequence from the database, so it works on any node and for finished
instances. `tsuzuki:journal(Id)` reads the journal.

## Consequences

- An event is durable once `send/2` returns, whichever node runs the instance.
- Delivery to an instance on another node waits for that node's sweep
  (default 2 s). LISTEN/NOTIFY to cut that latency is deferred; the sweep
  stays as the correctness backstop.
- Order is the inbox id order, which is commit-time order per sender; two
  concurrent senders to one instance have no order between them.
- A writer of `tsuzuki_inbox` without the key cannot forge an event (ADR
  0009) but can copy an existing row, so the event is delivered twice. Bind
  the row id into the MAC if that matters; deferred.
- Cross-node calls need distribution or a reply channel; not in scope.
