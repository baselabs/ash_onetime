<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0023: Operation holds

This record explains how a host keeps a completed idempotency claim and its
response replayable while the operation it represents remains open.

## Decision

Set a hold on the claim in the same transaction as completion. Ash actions
choose a reference through `AshOnetime.Hold.reference/2`. Transaction hosts
pass `hold: reference` to `AshOnetime.Transaction.complete/3`. The caller
chooses the reference, which must be a 1 to 255 byte UTF-8 string without NUL.
The database CHECK permits holds only on completed claims.

Release the hold as part of the transaction that settles the operation.
`Transaction.release/2` and the Ash change `AshOnetime.Changes.ReleaseHold`
clear all visible matches for the reference in the selected logical
partition and schema. Callers keep references unique per logical partition
when they intend to release only one operation. A settling rollback keeps
the hold, and a concurrent settlement can miss a hold that has yet to commit.

## Context and consequences

The stored response can describe a still-open operation after the admission
transaction commits. A TTL alone could drop its replay protection before
the operation settles. An unreleased hold preserves the claim and response
indefinitely. Origin cleanup and response expiry skip held claims, and
database triggers refuse ordinary claim deletion and response expiry.

Release starts at least the full claim retention interval from statement
time and preserves any later claim deadline. The update trigger advances
the response deadline by the same amount when only the claim deadline
changes, preserving any difference between the two deadlines.
`Store.held_backlog/1` and the live doctor report the backlog visible to
their role. [Operations guide](../../documentation/topics/operations/operations.md#operation-holds)

Payload partition roll may relocate a held payload from DEFAULT into its
monthly table in the same transaction. The hold and payload remain intact.
Prune requires proven emptiness before dropping a monthly table. Trusted
replica-mode apply and owner DDL are administrative boundaries for the
ordinary guards. [RLS-safe prune](0013-rls-safe-prune-under-the-table-owner.md)

## What would change it

A replacement must keep the claim and response protected until the
settlement commits, preserve replay after release through the promised
retention intervals, and prove those guarantees for concurrent maintenance
and rollback.

## Implementation

- `Admission.complete/2`, `Hold.validate_reference/1`, `ReleaseHold.change/3`, and `Transaction.complete/3` and `release/2`. [Admission](../../lib/ash_onetime/admission.ex), [hold callback](../../lib/ash_onetime/hold.ex), [Ash change](../../lib/ash_onetime/changes/release_hold.ex), [transaction](../../lib/ash_onetime/transaction.ex)
- `Store.Postgres.complete_transaction/6`, `release_query/2`, and `held_backlog/1`. [PostgreSQL store](../../lib/ash_onetime/store/postgres.ex)
- Database checks, expiry and delete guards, and partition relocation. [Install template](../../priv/templates/migrations/install.exs), [claim update guard](../../priv/templates/migrations/external_state/claims.sql), [expiry](../../priv/templates/migrations/maintenance/expire.sql), [delete guard](../../priv/templates/migrations/maintenance/guard_idempotency.sql), [roll](../../priv/templates/migrations/maintenance/roll.sql)
- Hold, settlement, and rollback cases. [Store tests](../../test/ash_onetime/operation_hold_test.exs), [Ash action tests](../../test/ash_onetime/operation_hold_action_test.exs), [expiry tests](../../test/ash_onetime/external_state/response_expiry_test.exs)
