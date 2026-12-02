<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0002: Abandoned processing-claim reaper

The opt-in reaper bounds abandoned local idempotency claims. A local processing
claim is eligible only after its retention deadline, the requested abandonment
horizon, and the hard one-day floor. The delete guard rechecks those conditions.

Reap uses database time and a bounded `FOR UPDATE SKIP LOCKED` batch. Its transaction-local
cutoff authorizes only that guarded deletion. Cleanup continues to skip processing claims.

External and historical unclassified claims survive while open. Their locality
is fixed at insertion. `ash_onetime_reap_idempotency(integer, bigint)` selects
only local processing claims. The `ash_onetime_guard_idempotency_delete()`
trigger independently refuses ordinary deletion of an open external or
unclassified claim. [Reap selection](../../priv/templates/migrations/maintenance/reap.sql),
[delete guard](../../priv/templates/migrations/maintenance/guard_idempotency.sql)

The reap-surviving derived operation key proposed in ADR 0009 remains rejected.
The external claim itself survives with its original UUID and per-attempt
outcomes. The peer continues to receive that UUID as its operation key.
[Durable external claims](0014-durable-external-claims.md),
[maintenance survival cases](../../test/ash_onetime/external_state/maintenance_survival_test.exs)

Schedule reap explicitly and size the horizon beyond legitimate in-flight work. It bounds
steady-state growth only when scheduled; edge rate limits control admission bursts.
