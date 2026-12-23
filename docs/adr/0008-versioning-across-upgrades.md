# 8. Versioning state and handlers across code upgrades

Date: 2026-12-23

## Status

Proposed.

## Context

An instance that waits two days lives through deployments. Its snapshot was
written by one version of the callback module and is resumed by another,
possibly during a rolling deployment where old and new nodes claim from the
same table.

Because tsuzuki resumes from snapshots rather than replaying handler code
(ADR 0002), handler logic may change freely. What must stay readable is the
shape of `State` and `Data`.

## Decision

The callback module may export `data_vsn/0`, returning a non-negative
integer (default `0`). Each snapshot stores the version that wrote it.

On resume:

- same version: resume;
- stored version lower: call the user's `code_change(OldVsn, State, Data,
  tsuzuki)`, `gen_statem`'s own callback with `Extra = tsuzuki`, which
  returns `{ok, NewState, NewData}`; the converted snapshot is committed with
  the next transition. Without `code_change/4`, or if it fails, the resume
  fails;
- stored version higher: refuse. This is an old node in a rolling deployment
  that claimed an instance a new node already upgraded.

A refused or failed resume crashes the starting process and leaves the row as
it is. The lease lapses and another node claims it (ADR 0005): in a rolling
deployment, a new node.

The module itself is stored by name and must exist on the resuming node; an
unknown module refuses the resume the same way. Renaming a module needs a
migration of the rows.

Effects are keyed by name (ADR 0004); renaming one changes its key.

## Consequences

- Handler code changes need no ceremony. Data shape changes need a version
  bump and a `code_change/4` clause, as `gen_statem` hot upgrades do.
- Old and new nodes can run side by side: an old node never writes over a
  newer snapshot.
- Removing a state from the module while instances sit in it strands them;
  `code_change/4` is where they are moved.
