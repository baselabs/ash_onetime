<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0015: Claim recovery and delivery ownership

## Decision

AshOnetime owns the per-claim ledger. The committed claim records the current attempt,
the outcome relation records held and proven-absent attempts, and the caller transaction
records completion with its response. A complete claim takes precedence over any outcome
row. No success row is written before completion. A caller that dies after peer success
and before commit leaves an unresolved attempt.

The consumer owns scheduling, retry policy, and records for delivering effects downstream.
A same-database outbox belongs in the caller's transaction. Its worker can claim and send
those rows independently after commit. Recovery proves an existing effect or accounts for
its absence. Reconciliation uses the library's pending and recovery actions. Retention of
unresolved work follows [ADR 0014](0014-durable-external-claims.md).

## Ownership and finalization

The recovery action runs with Ash authorization in its transaction. The library reads the
claim's admitted binding without a row lock, checks the current actor and tenant against
that binding, and rechecks its identity and digest under `FOR NO KEY UPDATE`. The peer
receives the original claim id and the context captured at admission. Proven results use
the consumer's authorized local completion action. The response is stored under the
admitted contract in that transaction. A failure during local completion rolls it back
and the outcome worker records the held attempt on its own connection.

The resource's declared Repo supplies the caller, grant, and outcome connections.
Recovery uses the physical schema of the protected action and resolves actor,
tenant and context through Ash.
Outside a caller transaction, recovery honors any trusted instance of that Repo.
Inside a caller transaction, the selected instance must already hold the transaction.
Selecting another instance in a transaction or selecting an instance started by
a different Repo module returns `:invalid_request` before recovery reads a claim.

Pre-2.0 claims have no ownership binding. Recovery and state lookups by id return the usual
claim-not-found error and pending pages omit them. Original-key retries retain the existing
recover-first behavior with a nil binding. The stored columns remain NULL.

## Implementation

- [Recovery action, state, and pending](../../lib/ash_onetime/recovery.ex) and [binding](../../lib/ash_onetime/recovery/binding.ex)
- [Committed grant, caller lock, and outcome writes](../../lib/ash_onetime/store/postgres.ex) and [immutable claim fields](../../priv/templates/migrations/external_state/claims.sql)
- [Caller-transaction completion](../../lib/ash_onetime/admission.ex) and [original-key recovery](../../lib/ash_onetime/external_recovery.ex)
- [PostgreSQL recovery and contention proofs](../../test/ash_onetime/external_state/claim_recovery_test.exs) and [executable reconciliation](../../documentation/livebooks/external-recovery.livemd)
