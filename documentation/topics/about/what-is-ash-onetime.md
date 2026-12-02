<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# What is AshOnetime?

AshOnetime protects effects declared on AshPostgres actions. Use it when retries can
reach your application more than once or a verified proof must grant a single use.
PostgreSQL decides admission under the operation, scope, and key you declare.

## Strategy selection

| Requirement | Boundary |
| --- | --- |
| Retry the same local write and return its previous result. | [Idempotency](../strategies/idempotency.md) |
| Refuse a verified proof that has already been spent. | [One-time nonces](../strategies/one-time-nonces.md) |
| Append a fact only if the facts used for the decision are current. | [Context boundaries](../admission/context-boundary.md) |
| Reserve a key in an existing Ecto transaction. | [Transaction-owned admission](../admission/transaction-owned-admission.md) |
| Protect a peer effect that supports stable operation keys and outcome lookup. | [External effects and recovery](../admission/external-effects.md) |

## PostgreSQL admission

A local idempotent action commits the key claim, effect, and classified result together.
The uniqueness constraint settles concurrent claims. The declared fingerprint detects reuse
of the same key with a different request, and the response codec restores the declared Ash
result on replay. This replaces the pre-read, claim table, and result storage an application
would otherwise maintain itself.

AshOnetime protects transactional PostgreSQL effects. Reads and resources using other data
layers fall outside that boundary. Use application policies for authorization and a
[transactional outbox](../../how-to/transactional-outbox.md) for delivery after commit.
See the [security model](../security/security-model.md) for the trust boundaries.
