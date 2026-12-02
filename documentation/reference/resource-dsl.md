<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Resource DSL

Configure keyed protection on an AshPostgres resource with `AshOnetime.Resource`.
This page explains the declaration's scope, key sources, and strategy options.
Choose a strategy and a nonempty scope for each protected transactional action.

```elixir
use Ash.Resource,
  domain: MyApp.Domain,
  data_layer: AshPostgres.DataLayer,
  extensions: [AshOnetime.Resource]

onetime do
  install MyApp.Onetime

  protect :charge do
    strategy :idempotency
    scope [{:tenant, MyApp.TenantScope}, {:static, "charge"}]
    key [{:client, :request_key}, {:attribute, :account_id}]
    fingerprint arguments: [:amount], attributes: [:account_id]
    response AshOnetime.Codec.Resource, fields: [:id, :status], classify: MyApp.Classifier
    retention {24, :hour}
    on_definite_store_failure :fail_closed
    limits max_cache_entry_bytes: 1_048_576
  end

  protect :redeem do
    strategy :one_time_nonce
    scope [{:static, "redemption"}]
    key {:verified, :proof, MyApp.Verifier}
    window max_age: {10, :minute}, clock_skew: {15, :second}
  end
end
```

## Context boundaries

A resource can additionally opt into conditional-append semantics over an append-only
fact table. The section names the table; `AshOnetime.Boundary.read/3` and
`append_if/5` (or `AshOnetime.Boundary.Change` on a create action) enforce
"admit only if nothing matching changed since read". Every call requires `:tenant`.

```elixir
context_boundary do
  fact_table "refund_facts"
end
```

See [Context boundaries](../topics/admission/context-boundary.md) for the query language, the correctness
argument, and when to use a boundary instead of a counter row.

## Scope and key sources

Scope accepts `{:static, value}`, `{:argument, name}`, `{:attribute, name}`, and
`{:tenant, resolver}`. A runtime resolver must return nonempty canonical data; a missing
tenant or argument is an error, never a global scope.

Keys accept `{:client, argument}`, `{:argument, argument}`, `{:external, argument}`,
`{:attribute, attribute}`, `{:verified, argument, verifier}`, and `{:minted, minter}`.
Nonce protection requires only verified or minted sources. Verification callbacks return
`AshOnetime.Verified`; action input cannot supply trusted timestamps, algorithms, or
verification state. Choose either verified sources or one minted source for a nonce key;
a minted source cannot be combined with another source because fresh minting would change
the authoritative replay key on every attempt. Idempotency keys, by contrast, must be
deterministic for the same logical operation: the same request must yield the same key so
admission can match a prior claim. A nondeterministic source such as a fresh `{:minted, minter}`
would produce a new key on every attempt and never match, defeating idempotency; use stable
sources like `{:client, ...}`, `{:argument, ...}`, `{:attribute, ...}`, or a `{:verified, ...}`
proof whose descriptor is stable.

`response_retention {count, unit}` optionally gives replay bytes a shorter lifetime than the
claim. It defaults to `retention`, must be positive and cannot exceed it. Maintenance expires
the response independently; matching retries then return `:response_expired` without dispatch.

## Strategy options

Idempotency requires `fingerprint`, `response`, and positive `retention`. The response
codec receives an explicit field allowlist and a classifier that chooses store, reject,
or rollback. `on_definite_store_failure :execute_untracked` is available only to
idempotency and only for proof that admission was never dispatched. `limits` bounds
canonical input and cache payload work.

Nonce requires `window` and deliberately has no response, top-level `retention`, external-effect,
or failure-direction option. Its optional `window retain_for:` duration extends claim retention
without changing `max_age` acceptance; it defaults to `max_age` and cannot be smaller.
`hold MyApp.OperationHold` is idempotency-only and requires `reference/2`, returning
`{:hold, reference}` or `:none` from the action outcome. Release the reference in the settling
transaction with `AshOnetime.Changes.ReleaseHold`; see [Idempotency](../topics/strategies/idempotency.md#keep-an-open-operation-s-record).
`external_effect` is idempotency-only and requires a recoverable
adapter; its pre-peer claim lock serializes concurrent same-key retries
(`external_lock_timeout_ms` defaults to 2,000 ms). The optional `recovery` block
declares the Ash actions for [recovery by claim ID](../topics/admission/external-effects.md#recovery-by-claim-id).

Protected generic Reactor actions use Ash's native runner and input verification. The
verification runs after resource compilation so a Reactor step can reference that resource.

Compile-time validation rejects read or nontransactional actions, duplicate protections,
empty scope, missing references, reserved verification inputs, unsafe replay callbacks,
excessive bounds, and every strategy-incompatible option before the resource loads.
Use `AshOnetime.Resource.Info.protection/2` and `protections/1` for normalized read-only
introspection.

The generated [Spark DSL reference](../dsls/DSL-AshOnetime.Resource.md) is the exact option
shape.
