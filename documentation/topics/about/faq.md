<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Frequently asked questions

Use this page to troubleshoot scope, fingerprints, contention, and response setup.
Each answer links to the contract that applies to the action.

## Scope selection

Include all tenant and principal components needed to isolate the action. Attribute
multitenancy requires the tenant attribute or a tenant resolver in the scope.
Context multitenancy isolates the tenant in its schema. See
[Resource DSL](../../reference/resource-dsl.md#scope-and-key-sources).

## Fingerprint inputs

List every varying action argument and attribute that changes the effect. A charge
may need to bind the amount, currency, fee, and destination. See
[Idempotency](../strategies/idempotency.md) for the distinction between a scoped key
and its request fingerprint.

## Requests already in progress

`:request_in_progress` means the action still owns the claim or the external claim lock
could not be acquired within the configured wait. Retry the same key and inputs.
See [External effects and recovery](../admission/external-effects.md#execution-and-retries)
for the remote-effect cases.

## Missing replay marker

A `nil` result from `AshOnetime.replayed?/1` means the replay marker is absent.
Tracked nonce actions that return a resource record report `false`.
See [Replay results](../strategies/replay.md#results-without-a-marker) for the
untracked, unprotected, and primitive-return cases.

## Response declaration failures

Check the codec exports, format tag, classifier callback, and field names. The
[response configuration](../strategies/idempotency.md#response-configuration) lists
the required shapes.

## Delivery guarantees

AshOnetime protects local admission. When delivering through a worker, use a
[transactional outbox](../../how-to/transactional-outbox.md) and receiver-side
deduplication. For strategy selection, see [What is AshOnetime?](what-is-ash-onetime.md).
