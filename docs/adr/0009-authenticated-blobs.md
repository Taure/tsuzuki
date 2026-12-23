# 9. Authenticated blobs

Date: 2026-12-23

## Status

Proposed.

## Context

Snapshots, inbox events, journal entries and effect results are Erlang terms
stored with `term_to_binary`. gakudan's ADR 0027 found what that means when
the rows are read back with `binary_to_term/1`: anyone who can write the
tables can create atoms on every node that reads them, and can hand the
process a state, data or effect result of their choosing. For tsuzuki, a
forged effect result is a payment that "succeeded".

## Decision

Every blob carries an HMAC-SHA256 under a key the database does not hold,
configured as a reference: `{env, Name}` or `{Module, Function}`, at least 32
bytes, resolved on each use and never stored in state. A literal key is
refused, and without a key tsuzuki does not start.

Each kind has its own domain tag and binds its identity:

- snapshot: `tsuzuki/snapshot/v1`, instance id;
- journal entry: `tsuzuki/journal/v1`, instance id, sequence;
- inbox event: `tsuzuki/inbox/v1`, instance id;
- effect result: `tsuzuki/effect/v1`, effect key.

On read the MAC is compared in constant time before a byte is decoded, and a
verified blob is decoded with `binary_to_term(Blob, [safe])`. A blob over
`max_bytes` (default 8 MiB) is refused on write and on read. A snapshot's
status and sequence number are inside the blob and must match the row's
columns, which catches an edited column and a snapshot copied back from an
older row of the same instance (ADR 0027's cheap rollback check).

A refused snapshot fails the resume (ADR 0008's path: the row is left as
evidence, the lease lapses, it is retried). A refused inbox event or effect
result crashes the instance the same way.

## Consequences

- A database writer without the key cannot change state, events or effect
  results, and cannot create atoms through them.
- Not prevented: deleting rows, copying an inbox row (ADR 0007), and rolling
  an instance back to an older snapshot together with its sequence number.
  Detecting those needs an anchor outside the tables; deferred, as in
  gakudan.
- One more secret to manage; losing it makes every instance unreadable.
- `[safe]` refuses a term naming an atom the node does not have, so the
  user's modules must be loaded before instances resume (true in a release).
