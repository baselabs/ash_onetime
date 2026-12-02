<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0019: Context-boundary conditional append

This record explains how a host can append facts when a decision depends on
earlier facts across rows, and which writers must participate in that guarantee.

## Decision

Use an append-only fact table and a bounded, tag-anchored query. Every matching
fact must carry at least one tag named by the query, so its writer and the
conditional appender share a lock. Each append requires an explicit tenant
and the caller's PostgreSQL `READ COMMITTED` transaction.

`AshOnetime.Boundary.read/3` gets the page and cutoff from one PostgreSQL
statement snapshot. It selects matching facts in descending sequence order
with a positive limit, so the first row supplies the maximum matching
sequence. An empty result supplies cutoff `0`. A concurrent commit after
the read snapshot leaves the page and cutoff describing the same context.
[Boundary read implementation](../../lib/ash_onetime/boundary.ex)

`AshOnetime.Boundary.append_if/5` locks the sorted, deduplicated union of query
tags and appended fact tags using transaction advisory locks keyed by tenant
and tag. It then checks for matching sequences greater than the supplied
cutoff. A match returns `{:error, {:context_changed, max_seq}}`. Otherwise the
insert allocates its sequences under those same locks.

## Context and consequences

A fact may change a decision even when it belongs to a different row. The
post-lock check gets a fresh statement snapshot, so a matching writer that
commits while the append waits is visible to the check. A rejected caller
reads again and makes a fresh decision. Writers with disjoint tags generally
proceed independently, subject to advisory hash collisions.

Participating writers use the same lock protocol. The generated fact table
rejects row updates and deletes, and its insert path is ordinary SQL.
A writer that bypasses the boundary can therefore bypass its lock protocol.
The Ash change runs the append in the create transaction, so rollback removes
both the appended facts and the action's writes.

## What would change it

A different predicate or storage model must prove that every matching writer
conflicts with the cutoff check and that a waiting check observes the winning
writer's commit. The returned cutoff must describe the same snapshot as the
page.

## Implementation

- `Boundary.read/3`, `append_if/5`, and `append_under_locks/6`. [Boundary](../../lib/ash_onetime/boundary.ex)
- `Boundary.Query.validate/1`, `Boundary.Change.change/3`, and the generated append-only triggers. [Query](../../lib/ash_onetime/boundary/query.ex), [change](../../lib/ash_onetime/boundary/change.ex), [migration template](../../priv/templates/migrations/fact_tables.exs)
- Input validation, stale cutoffs, and concurrent writers. [Boundary tests](../../test/ash_onetime/boundary_test.exs), [contention tests](../../test/ash_onetime/boundary_contention_test.exs), [integration guide](../../documentation/topics/admission/context-boundary.md)
