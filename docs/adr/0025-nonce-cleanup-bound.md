<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0025: Nonce cleanup bound

This record explains how a store keeps a nonce proof refused after cleanup
removes its claim, whatever the database clock did in between.

## Decision

Each store schema owns one row, `ash_onetime_nonce_cleanup_bound`, holding the
latest cutoff under which any nonce claim left the store. Installation and the
external-state upgrade set it to their own transaction time. Nonce cleanup
moves it to `GREATEST(bound, transaction_timestamp())` before deleting, in the
same transaction, including empty batches. That is the cutoff `eligible.sql`
applies.

Admission refuses a proof whose acceptance deadline is at or before the bound.
The acceptance deadline is `issued_at + max_age + clock_skew + cleanup margin`,
the latest sibling's for a composite proof. It does not use the stored
`retain_until` or the presented `retain_for`. Every claim kept a stored
deadline of at least `issued_at + retain_for + clock_skew + cleanup margin`,
and `retain_for` is at least `max_age`. A removed claim's acceptance deadline
is therefore at or before the bound, whatever retention a retry presents. The
guarantee assumes an operation keeps its `max_age` and `clock_skew`; widening
either widens acceptance by definition.

The refusal is the existing `:invalid_nonce_window`; a claim that still exists
for the proof returns `:nonce_already_used`. It sits inside the store's insert
statement, so every public admission path passes through it.

No path removes a claim the bound does not cover:

- The nonce delete guard refuses a deletion whose `retain_until` is above the
  bound.
- A trusted replica delete, by a role that can `SET ROLE` to the owner in
  `session_replication_role = replica`, first moves the bound to the claim's
  `retain_until` under the bound's key, as the owner. This works whether or not
  the bound relation is published. A replicated update of the bound itself is
  refused, so the bound is not published.
- The nonce guard refuses any update to a claim outside a trusted replica
  session. No package path updates a nonce claim, and a shortened
  `retain_until` would otherwise pass the delete guard. Withdrawing `UPDATE`
  from runtime roles was not an option: nonce collision handling locks the
  existing claim with `FOR UPDATE`, which needs that privilege.

A guard on the bound refuses deletion, lowering, and any update from a
transaction that does not hold the bound's key exclusively. Trust refuses a
bound relation without exactly one row, so status reports such a store as not
ready and every maintenance step refuses it. `ash_onetime_raise_nonce_cleanup_bound`
moves the bound to a given cutoff when that is later and never lowers it. It
is for components that removed claims under a cutoff of their own.

## Lock order

The bound uses the two-integer advisory key `(1095716418, bound relation OID)`.
Admission takes it shared in a statement before its insert statement. In read
committed isolation the insert statement takes its snapshot after the shared
key is granted, so it sees every committed update to the bound. A cleanup that
has deleted the matching claim still holds the key exclusively, so admission
waits for its commit and then reads the new bound. Reading the bound in the
insert's own snapshot is not enough: the insert's conflict check can wait out
an uncommitted deletion that the snapshot predates and then admit the proof.

Nonce cleanup and the handover routine take maintenance relation locks, then
the key exclusively, then the bound row; cleanup then locks and deletes claim
rows. The bound's guard takes no lock and refuses an update made without the
key, so no path locks the bound row before the key. The compound cleanup step
runs nonce cleanup first, so it takes the key before it locks any idempotency
or nonce row. Maintenance relation locks are `SHARE UPDATE EXCLUSIVE`, which
do not conflict with an admission's `ROW EXCLUSIVE`. Cleanup never holds a
claim row an admission waits for while it waits for that admission, so no
cycle forms with the maintenance lock or with admission.

A trusted replica delete locks its claim row before the key. An admission that
holds the key shared and inserts the same claim key waits for that delete, and
the delete waits for the admission's key. PostgreSQL's deadlock detector
cancels one of them. Neither outcome admits the proof.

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
package relation. A consumer with such a record hands its cutoff over through
the upgrade order in the upgrading guide.

## Implementation

- [Bound relation and grants](../../priv/templates/migrations/maintenance/nonce_bound.sql), [bound guard](../../priv/templates/migrations/maintenance/guard_nonce_bound.sql), [handover routine](../../priv/templates/migrations/maintenance/raise_nonce_bound.sql)
- [Cleanup](../../priv/templates/migrations/maintenance/cleanup_nonce.sql), [claim guard](../../priv/templates/migrations/maintenance/guard_nonce.sql), [trust](../../priv/templates/migrations/maintenance/trust.sql), [status](../../priv/templates/migrations/maintenance/status.sql)
- [Admission and the cleanup step](../../lib/ash_onetime/store/postgres.ex), the [live doctor](../../lib/mix/tasks/ash_onetime.doctor.ex), and the [advisory key catalog](../../documentation/topics/operations/operations.md#advisory-lock-keys)
- [Admission tests](../../test/ash_onetime/nonce_cleanup_bound_test.exs), [bound tests](../../test/ash_onetime/external_state/nonce_cleanup_bound_test.exs), [install tests](../../test/ash_onetime/external_state/nonce_cleanup_bound_install_test.exs), [upgrade and handover tests](../../test/ash_onetime/external_state/nonce_cleanup_bound_upgrade_test.exs), [restore test](../../test/ash_onetime/external_state/restore_test.exs)
