# 3. Commit protocol and journal schema

Date: 2026-12-23

## Status

Proposed.

## Context

"Journalled before it takes effect" has to mean something precise: which
writes, in which transaction, before which actions. It also has to fit kura,
the data layer the rest of the stack uses, and kura's rule that migrations are
generated from schemas.

## Decision

### Where the commit sits

`tsuzuki_instance` (the `gen_statem` callback module) handles every event in
this order:

1. Call the user's callback with the user's state and data. Effects inside it
   run and are recorded as they complete (ADR 0004).
2. Work out what the result changes: new state, new data, timers set or
   cancelled, inserted events, whether a state enter call is due, a stop.
3. If anything durable changed, or an effect ran, commit (below). If not (a
   `keep_state_and_data` with no actions, a `postpone`), commit nothing.
4. Return the result, with its actions, to `gen_statem`.

`gen_statem` executes actions only after the callback returns, so replies,
timer starts and inserted events all happen after the commit. If the commit
fails, the instance crashes before any of them happen.

### What one commit writes

One kura transaction on the configured repo:

- `UPDATE tsuzuki_instances SET seq = S + 1, snapshot = ..., status = ...,
  lease_expires_at = ... WHERE id = Id AND owner_id = Me AND seq = S`. Zero
  rows means another owner has the instance (ADR 0005): the transaction is
  rolled back and the instance stops without acting.
- `INSERT INTO tsuzuki_journal` one row for `S + 1`.
- If the event came from the inbox and was not postponed,
  `UPDATE tsuzuki_inbox SET consumed_seq = S + 1 WHERE id = InboxId AND
  consumed_seq IS NULL`.

The sequence number counts commits; `init/1` is commit 1.

### Tables

Generated as kura migrations by `rebar3_kura` from four schemas; never
written by hand. A host runs them through its own repo by listing `tsuzuki`
in the repo's `migration_apps/0`.

`tsuzuki_instances`, one row per instance:

| column | type | |
|---|---|---|
| `id` | string, primary key | the durable id the user chose, at most 255 bytes |
| `module` | string | the user's callback module |
| `status` | string | `running`, `done` or `failed` |
| `seq` | bigint | the last committed sequence number |
| `snapshot` | binary | `term_to_binary` of the snapshot map |
| `mac` | binary | ADR 0009 |
| `owner_id` | string, nullable | ADR 0005 |
| `lease_expires_at` | bigint, nullable | milliseconds since the epoch |
| `inserted_at`, `updated_at` | utc_datetime_usec | |

Index on `(status, lease_expires_at)` for the claim sweep.

`tsuzuki_journal`, append only, primary key `(instance_id, seq)`: `kind`
(the event type as text: `init`, `cast`, `call`, `info`, `enter`,
`state_timeout`, `timeout`, `internal`, `stop`), `entry` (binary: the event,
the state it led to, a stop reason), `mac`, `inserted_at`. The data is not
copied into the journal; the snapshot holds it.

`tsuzuki_effects`, primary key `key` (ADR 0004): `instance_id`, `seq`,
`name`, `result` (binary), `mac`, `inserted_at`. Index on `instance_id`.

`tsuzuki_inbox`, primary key `id` (bigserial): `instance_id`, `event`
(binary), `mac`, `consumed_seq` (nullable), `inserted_at`. Index on
`(instance_id, consumed_seq)`.

### Postgres only

Ownership relies on row locks and on a compare-and-set `UPDATE` (ADR 0005),
and recording an effect uses `INSERT ... ON CONFLICT DO NOTHING RETURNING`.
tsuzuki requires `kura_postgres`. SQLite would work for one node but is not
supported in the first version.

## Consequences

- No action of a transition is visible outside the instance before the
  transition is durable.
- One round trip per committed transition (the transaction is three
  statements on one connection). A `gen_statem` that handles thousands of
  events a second per instance is the wrong fit; one that waits for humans,
  payments and timers is the target.
- The schema is generated, so changing it is a schema edit plus
  `rebar3 compile`, and the host picks up the migration through its repo.
