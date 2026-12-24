# Tsuzuki 続き

A durable `gen_statem` for Erlang.

Each instance is an ordinary OTP `gen_statem` process. tsuzuki journals every
transition to PostgreSQL, through [kura](https://hex.pm/packages/kura), before
the transition's actions run. After a node restart the instance is resumed on
some node from the step it reached: its state, its data, its pending timers
and its unhandled events. Side effects are recorded, so one that completed is
not run again.

It is the BEAM's answer to Temporal and Restate for one shape of problem: a
process that waits for people, payments and deadlines, and must not forget
where it was.

Status: first version, not on Hex yet. What it does not do yet is listed under
Deferred.

## Why not plain `gen_statem`?

tsuzuki is not a new state machine; it *is* `gen_statem`
([ADR 0001](docs/adr/0001-build-on-gen-statem.md)). Your module keeps
`gen_statem`'s callbacks, return tuples and actions. tsuzuki adds what
`gen_statem` does not have:

- a journal written before a transition takes effect;
- resume on `init` from the last committed step;
- recorded effects with idempotency keys;
- a lease, so an instance runs on one node at a time and moves when its node
  dies;
- timers that survive restarts;
- lookup and durable events by an id you choose.

Porting a `gen_statem`: change `-behaviour(gen_statem)` to
`-behaviour(tsuzuki)`, start it with `tsuzuki:start/3`, send it events with
`tsuzuki:send/2` or `tsuzuki:call/2`, and wrap side effects in
`tsuzuki:effect/4`.

## Example: an approval flow

An order needs an approver. Ask for approval, wait up to two days, charge the
card once approved, then finish.

```erlang
-module(approval).
-behaviour(tsuzuki).

-export([callback_mode/0, init/1, requested/3, approved/3]).

callback_mode() -> [state_functions, state_enter].

init(#{order := Order, amount := Amount}) ->
    {ok, requested, #{order => Order, amount => Amount}}.

requested(enter, _Old, #{order := Order}) ->
    ok = tsuzuki:effect(ask, approvals, ask_approver, [Order]),
    {keep_state_and_data, [{state_timeout, 2 * 24 * 60 * 60 * 1000, expire}]};
requested(cast, {approve, By}, Data) ->
    {next_state, approved, Data#{approved_by => By}};
requested(cast, reject, Data) ->
    {stop, normal, Data#{outcome => rejected}};
requested(state_timeout, expire, Data) ->
    {stop, normal, Data#{outcome => expired}}.

approved(enter, _Old, #{order := Order, amount := Amount} = Data) ->
    {ok, Receipt} = tsuzuki:effect(charge, payments, charge, [Order, Amount]),
    {stop, normal, Data#{outcome => charged, receipt => Receipt}}.
```

The effect functions get an idempotency key as their first argument:

```erlang
%% payments.erl
charge(Key, Order, Amount) ->
    psp:charge(#{order => Order, amount => Amount, idempotency_key => Key}).
```

Start it, and approve it the next day from any node:

```erlang
{ok, _Pid} = tsuzuki:start(~"order-1042", approval, #{order => 1042, amount => 4900}).

%% a day later, in an HTTP handler on any node
ok = tsuzuki:send(~"order-1042", {approve, ~"maria"}).

{ok, #{status := done, data := #{outcome := charged}}} = tsuzuki:get(~"order-1042").
```

What survives what:

- **The node restarts while waiting.** Another node (or this one, once back)
  claims the instance after its lease lapses, resumes it in `requested` and
  arms the state timeout with the time left. The approver is not asked again:
  the enter call had committed.
- **The approval arrives while no node runs it.** `send/2` stores it; it is
  delivered when the instance is resumed.
- **Nobody answers for two days.** The timeout fires, also after restarts,
  and the instance stops with `outcome => expired`.
- **The node dies after charging, before committing.** The resumed instance
  runs `approved`'s enter call again; `charge` is recorded, so it returns the
  recorded receipt. If the crash came after the charge but before it was
  recorded, `charge` runs again with the same key, and the payment provider
  drops the duplicate. That window is the reason for the key
  ([ADR 0004](docs/adr/0004-recorded-effects.md)).

## API

```erlang
tsuzuki:start(Id, Module, Args) -> {ok, pid()} | ignore | {error, already_started | term()}.
tsuzuki:send(Id, Event) -> ok | {error, not_found | stopped | bad_id | term()}.
tsuzuki:call(Id, Request) -> Reply.
tsuzuki:call(Id, Request, Timeout) -> Reply.
tsuzuki:whereis(Id) -> pid() | undefined.
tsuzuki:get(Id) -> {ok, #{state, data, status, seq}} | {error, not_found | term()}.
tsuzuki:journal(Id) -> {ok, [#{seq, kind, event, state}]} | {error, term()}.
tsuzuki:effect(Name, Module, Function, Args) -> Result.
```

`Id` is a binary of at most 255 bytes. `send/2` events arrive as `cast`;
`call/2,3` requests as `{call, From}`.

Callbacks: `callback_mode/0`, `init/1`, and `StateName/3` or `handle_event/4`
as in `gen_statem`; optionally `data_vsn/0` and `code_change/4` for data
upgrades ([ADR 0008](docs/adr/0008-versioning-across-upgrades.md)),
`terminate/3` and `format_status/1`.

### What is durable

| | |
|---|---|
| state, data, state enter calls | yes |
| `state_timeout`, `{timeout, Name}`, event `timeout` | yes, re-armed with the time left |
| `{next_event, ...}` | yes |
| events from `send/2`, including postponed ones | yes, from the moment `send/2` returns |
| `call/2,3` and `info` messages | no; a transition they cause is |
| `{reply, From, _}` | sent after the commit; lost if the caller is gone |
| `stop` | final: status `done` (`normal`) or `failed` |
| `change_callback_module` and friends | not supported |

The full table and the reasons are in
[ADR 0001](docs/adr/0001-build-on-gen-statem.md).

## Configuration

```erlang
[{kura, [
    {repos, #{
        my_repo => #{
            backend => kura_backend_postgres,
            host => "localhost",
            database => "my_app",
            user => "postgres",
            password => "postgres"
        }
    }}
]},
 {tsuzuki, [
    {repo, my_repo},
    {key, {env, "TSUZUKI_KEY"}},
    {lease_ttl_ms, 30000},
    {sweep_ms, 2000}
]}].
```

`key` is required: every stored term is authenticated
([ADR 0009](docs/adr/0009-authenticated-blobs.md)). Generate one with
`openssl rand -base64 48`.

tsuzuki's tables are kura migrations shipped in the package. List `tsuzuki`
in your repo's `migration_apps/0` and `kura_migrator:migrate/1` runs them.

## Deferred

Not in the first version:

- **Passivation.** A waiting instance stays a hibernated process holding its
  lease. Releasing both while it waits needs a `wake_at` deadline covered by
  the claim sweep, or a shigoto job ([ADR 0006](docs/adr/0006-durable-timers.md)).
- **Faster cross-node delivery.** An event for an instance on another node
  waits for that node's sweep (2 s by default). LISTEN/NOTIFY would cut that;
  the sweep stays as the backstop.
- **Cross-node calls.** `call/2,3` works on the node running the instance.
- **A retry limit.** A transition that keeps crashing is retried every lease
  TTL; there is no dead-letter state yet.
- **Retention.** The journal, effect records and consumed inbox rows are kept.
- **Fork from a step**, a **pluggable store** (SQLite, an in-memory double)
  and **effects from worker processes**: what gakudan needs to adopt tsuzuki
  ([ADR 0010](docs/adr/0010-gakudan-adoption.md)).
- **Stronger tamper evidence.** Copying an inbox row or rolling an instance
  back together with its sequence number is not detected
  ([ADR 0009](docs/adr/0009-authenticated-blobs.md)).
- **Asynchronous start.** `init/1` and resume run inside the instance
  supervisor's `start_child`, a database round trip each.

## Design

| ADR | |
|---|---|
| [0001](docs/adr/0001-build-on-gen-statem.md) | Build on `gen_statem`, not a new state machine |
| [0002](docs/adr/0002-snapshot-plus-journal.md) | Snapshot plus journal, not event-sourced replay |
| [0003](docs/adr/0003-commit-protocol-and-schema.md) | Commit protocol and journal schema |
| [0004](docs/adr/0004-recorded-effects.md) | Recorded effects and idempotency keys |
| [0005](docs/adr/0005-ownership-leases-and-fencing.md) | Leases for liveness, compare-and-set for safety |
| [0006](docs/adr/0006-durable-timers.md) | Durable timers, and why not shigoto |
| [0007](docs/adr/0007-events-by-durable-id.md) | Start, lookup and the inbox |
| [0008](docs/adr/0008-versioning-across-upgrades.md) | Versioning across code upgrades |
| [0009](docs/adr/0009-authenticated-blobs.md) | Authenticated blobs |
| [0010](docs/adr/0010-gakudan-adoption.md) | How gakudan could adopt tsuzuki |

## Licence

MIT. See `LICENSE`.
