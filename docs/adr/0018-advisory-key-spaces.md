<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0018: Advisory key spaces

This record explains how maintenance runners and context-boundary writers
coordinate in one PostgreSQL database during rolling upgrades.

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

Boundary writers in 2.0 take a two-integer key and then a bigint key for each tag
in sorted, deduplicated tag order. The pair is `(hashtext(tenant), hashtext(tag))`.
The bigint packs the tenant hash above the masked tag hash. PostgreSQL records
bigint keys with `pg_locks.objsubid = 1` and pairs with `objsubid = 2`, even when
both forms carry the same 64 bits.

## Rolling upgrades

Writers on 1.9.2 take the same pair keys in the same tag order. The shared pair
serializes the cutoff check across versions. In 2.0 every holder of the bigint
also owns the corresponding pair, so introducing the bigint adds no lock cycle
between these writers. A later release drops the pair when its rolling upgrade
starts from 2.0 or later, since every 2.0 writer already holds the bigint.

Boundary pairs share the two-integer space with maintenance for this release.
A collision needs `hashtext(tenant)` to equal one of the four maintenance classes
and `hashtext(tag)` to equal a payload parent OID cast to `integer`. A colliding
boundary writer can wait, or the maintenance pass can report one step as
`:skipped`. The cutoff check still runs under the writer locks.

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
