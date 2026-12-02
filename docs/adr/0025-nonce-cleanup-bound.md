<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0025: Nonce cleanup bound

This record explains how a store keeps a nonce proof refused after cleanup
removes its claim, whatever the database clock did in between.

## Decision

Each store schema owns one row, `ash_onetime_nonce_cleanup_bound`, holding the
latest eligibility cutoff any nonce cleanup has used. Installation and the
external-state upgrade set it to their own transaction time. Nonce cleanup
moves it to `GREATEST(bound, transaction_timestamp())` before deleting, in the
same transaction, including empty batches. That is the cutoff `eligible.sql`
applies.

Admission refuses a proof whose cleanup deadline is at or before the bound. The
deadline is the one derived from the proof, `issued_at + retain_for +
clock_skew + cleanup margin`, not the stored `retain_until`. The refusal is the
existing `:invalid_nonce_window`; a claim that still exists for the proof
returns `:nonce_already_used`. It sits inside the store's insert statement, so
every public admission path passes through it.

The nonce delete guard refuses any deletion whose `retain_until` is above the
bound, so no path removes a claim the bound does not yet cover. A guard on the
bound refuses deletion and lowering. `ash_onetime_raise_nonce_cleanup_bound`
moves the bound to a given cutoff when that is later and never lowers it. It is
for components that removed claims under a cutoff of their own.

## Lock order

The bound uses the two-integer advisory key `(1095716418, bound relation OID)`.
Admission takes it shared in a statement before its insert statement. Cleanup,
the handover routine, and the bound's update guard take it exclusively before
the bound row; cleanup then locks and deletes claim rows. In read committed
isolation the insert statement takes its snapshot after the shared key is
granted, so it sees every committed update to the bound. A cleanup that has
deleted the matching claim still holds the key exclusively, so admission waits
for its commit and then reads the new bound. Reading the bound in the insert's
own snapshot is not enough: the insert's conflict check can wait out an
uncommitted deletion that the snapshot predates and then admit the proof.

The order is maintenance relation locks, then the bound key, then the bound
row, then claim rows. Admission takes only the bound key and the locks its own
insert takes. Maintenance relation locks are `SHARE UPDATE EXCLUSIVE`, which do
not conflict with an insert's `ROW EXCLUSIVE`. Cleanup takes the bound key
before it locks any claim row, so it never holds a row an admission waits for
while it waits for that admission. No cycle forms with the maintenance lock.

An advisory key matches the existing per-step keys and adds no write per
admission. A shared row lock on the bound would write a multixact to one hot
row on every admission. A cleanup waiting for the key holds back new
admissions in that schema until it acquires the key or its five-second lock
timeout expires.

## The failure this closes

Admission stores `GREATEST(cleanup deadline, now + margin)` and cleanup
deletes a claim once `now > retain_until`, both by the database clock. When the
database clock runs ahead of the application clock that accepts proofs,
cleanup can delete a claim whose proof the application still accepts. With no
record of the deletion, a second presentation of the same proof inserts a new
claim. A clock that later moves back widens the window, since the new claim's
stored deadline again sits in the future.

## Rejected alternative

A consumer-side trigger on `ash_onetime_nonce_claims` can record deleted
deadlines, but maintenance trusts only the package's exact relation shapes,
triggers, and routines. Allowing named extension triggers would let code that
the package does not ship run inside owner-executed maintenance and would
widen that trust model for every installation. The bound keeps the record in
the package, under the same shape, grant, and routine checks as every other
package relation.

## Implementation

- [Bound relation and grants](../../priv/templates/migrations/maintenance/nonce_bound.sql), [update guard](../../priv/templates/migrations/maintenance/guard_nonce_bound.sql), [handover routine](../../priv/templates/migrations/maintenance/raise_nonce_bound.sql)
- [Cleanup](../../priv/templates/migrations/maintenance/cleanup_nonce.sql), [claim delete guard](../../priv/templates/migrations/maintenance/guard_nonce.sql), [status](../../priv/templates/migrations/maintenance/status.sql)
- [Admission](../../lib/ash_onetime/store/postgres.ex) and the [advisory key catalog](../../documentation/topics/operations/operations.md#advisory-lock-keys)
- [Admission tests](../../test/ash_onetime/nonce_cleanup_bound_test.exs), [bound tests](../../test/ash_onetime/external_state/nonce_cleanup_bound_test.exs), [upgrade tests](../../test/ash_onetime/external_state/nonce_cleanup_bound_upgrade_test.exs)
