<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0018: Advisory key spaces

This record explains how maintenance runners and context-boundary writers
coordinate in one PostgreSQL database and how to switch writer versions.

## Decision

Maintenance uses the two-integer key space. The key pairs a fixed step class
with the physical response-payload parent OID cast to `integer`. PostgreSQL
preserves the OID's 32 bits through that cast, so each schema with a distinct
parent has a distinct key for each step.

The pass tries each step's key inside that step's transaction. A busy key
produces `:skipped` and leaves the runs ledger alone. Roll and prune keep the
same classes in their database routines, so a direct routine caller and an
orchestrated call contend on the same key. Both acquisitions inside an
orchestrated roll or prune belong to the same transaction.

Boundary writers take one bigint key per tag in sorted, deduplicated tag order.
The key packs the tenant hash above the masked tag hash. PostgreSQL records
bigint keys with `pg_locks.objsubid = 1` and two-integer keys with
`objsubid = 2`, even when both forms carry the same 64 bits.

## Deployment

The legacy boundary writer takes two-integer keys. A legacy writer and a bigint
writer could both pass a cutoff check while holding keys for the same tag in
different spaces. The writer cutover drains legacy transactions and then sends
appends only to upgraded nodes. Older nodes may continue to serve unrelated
traffic. Rollback drains in the other direction.
[Deployment order](../../documentation/topics/operations/upgrading.md#deployment-order)

## Implementation

- [Maintenance step transaction](../../lib/ash_onetime/store/postgres.ex)
  and [step outcomes](../../lib/ash_onetime/maintenance.ex).
- [Roll routine](../../priv/templates/migrations/maintenance/roll.sql),
  [prune routine](../../priv/templates/migrations/maintenance/prune.sql), and
  [key catalog](../../documentation/topics/operations/operations.md#advisory-lock-keys).
- [Boundary lock acquisition](../../lib/ash_onetime/boundary.ex) and
  [conditional append decision](0019-context-boundary-conditional-append.md).
- [Maintenance lock contention](../../test/ash_onetime/maintenance_test.exs)
  and [boundary key and contention tests](../../test/ash_onetime/boundary_contention_test.exs).
