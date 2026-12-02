<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0020: Host-owned transactions and logical partitions

This record explains how hosts that own an Ecto transaction use the claim
store and keep independent identities in the same PostgreSQL installation.

## Decision

`AshOnetime.Transaction.idempotency/2`, `nonce/2`, and `complete/3` use the
host's PostgreSQL `READ COMMITTED` transaction. The host controls commit and
rollback. Admission, the host's database effect, and any completion bytes
share that outcome. Completion also checks that the admission belongs to the
calling process.

The host supplies a local `{module, action}` operation and explicit bounded
partition, scope, and key values. Claim collision identity includes the
logical partition and the hashes of operation, scope, and key. The optional
schema prefix chooses the physical installation. Within that installation,
the logical partition separates otherwise identical locators.

## Context and consequences

Some hosts already own the transaction and response encoding for the effect.
The host supplies a fingerprint, codec identifier, and exact response bytes
for idempotency. Replay checks the fingerprint, codec, and persisted payload
integrity before returning bytes. Nonce admission requires verified facts
bound to the exact nonce key. The host remains responsible for authorizing
access to its locators, including outside-transaction nonce deadline reads.

The logical partition is persisted on claims and response payloads. The
upgrade backfills legacy rows into `global` and adds the partition to claim
uniqueness. Its down migration refuses while any non-global claim or payload
exists, so rollback cannot collapse distinct identities.

## What would change it

A different transaction model would need to preserve the single commit
outcome for admission and the host's writes. A locator change would need a
migration that preserves collisions within each partition and independence
across partitions, including for retained claims and payloads.

## Implementation

- `Transaction.common/2`, `operation_hash/1`, and the admission and completion calls. [Transaction](../../lib/ash_onetime/transaction.ex)
- `Store.Postgres.for_repo/3`, `transaction_preconditions/1`, and `logical_key/2`. [PostgreSQL store](../../lib/ash_onetime/store/postgres.ex)
- Admission, exact replay, rollback, partition isolation, and migration refusal. [Admission tests](../../test/ash_onetime/transaction_admission_test.exs), [upgrade tests](../../test/ash_onetime/store/logical_partition_upgrade_test.exs), [migration template](../../priv/templates/migrations/logical_partitions.exs), [host guide](../../documentation/topics/admission/transaction-owned-admission.md)
