<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Idempotency

Use idempotency for transactional effects that callers may retry. A matching retry
returns the classified result stored for the original request.

The logical admission identity is derived from the protected resource and action, explicit
scope components, and key components. A separate fingerprint binds request content. The
caller cannot override the operation hash. Reusing a key with a different fingerprint is
terminal and never executes again.

For local effects, PostgreSQL claims admission inside the Ash action's existing transaction.
The unique constraint decides concurrent races; there is no admission pre-read. The effect,
claim, encoded response, and response digest commit or roll back together. Caller-owned SQL
for admission and completion uses the changeset timeout.

A completed retry loads authoritative claim metadata and bytes, validates codec, digest,
fingerprint, and locator identity, then reconstructs the declared Ash return type without
running the action, notifications, or unsafe lifecycle hooks again.

Actions with the same key remain independent when their resource/action identity differs.
Actions with the same operation and key remain independent when their explicit scope differs.
Natural attribute keys and client-supplied keys have the same database race semantics.

## Response configuration

Choose a codec for the declared return type. Use `AshOnetime.Codec.Resource` for a
resource result and `AshOnetime.Codec.ActionResult` for a typed generic action result.
List only public, non-sensitive resource attributes in `fields`. For a primitive
generic return, leave the field list empty.

A custom codec implements `AshOnetime.Codec` with `format_tag/0`, `encode/3`, and
`decode/4`. Tags are 1 to 81 bytes from `A-Z`, `a-z`, `0-9`, `.`, `_`, and `-`.
Keep the codec compatible with retained responses.

The classifier implements `c:AshOnetime.ResponseClassifier.classify/2`. Use
`{:store, value}` for a replayable result. The `{:reject, value}` and `{:rollback, value}`
outcomes return `:response_rejected` and `:response_rollback`. An exception or
an invalid classifier outcome also fails completion.

## Failure direction

All sent, rolled-back, disconnected, or ambiguous admission outcomes fail closed. The only
optional untracked path is a checkout failure classified as never dispatched and not
applicable to a transaction. It requires explicit
`on_definite_store_failure :execute_untracked` and emits
`[:ash_onetime, :untracked_execution]`. This exception is retry-safe idempotency behavior;
it is structurally unavailable to one-time nonces.

An optional cache can replace authoritative response payload bytes only after PostgreSQL has
returned a complete claim and every cached identity and digest field matches. A cache miss,
timeout, circuit-open result, corrupt value, or stale entry falls back to authoritative bytes;
the cache never admits an effect.

Do not describe this as exactly-once delivery. The guarantee is a PostgreSQL-authoritative,
once-per-key local effect and typed replay within the declared retention boundary.

## Values only the executing caller receives

Some actions create a value that only the caller that ran them may ever see: an API key, a
recovery code, an initial password. Declare those values with `executing_only` and produce
them with an `AshOnetime.Producer` (or return them from an external effect's `execute/3`).
They are never stored, cached, logged or replayed; the stored response keeps only `fields`.

```elixir
defmodule MyApp.ApiKeys.Secret do
  @behaviour AshOnetime.Producer

  @impl true
  def produce(_changeset, _context),
    do: {:ok, %{secret: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)}}
end

onetime do
  install MyApp.Onetime

  protect :issue do
    strategy :idempotency
    scope [{:static, "api-key"}]
    key {:client, :request_key}
    fingerprint arguments: [:label], attributes: []
    response AshOnetime.Codec.Resource, fields: [:id, :label], classify: MyApp.ApiKeyClassifier
    executing_only [:secret]
    produce MyApp.ApiKeys.Secret
    retention {24, :hour}
  end
end
```

Run the action through `AshOnetime.deliver/2`, never through `Ash.create/2` or a code
interface; a direct call is refused with `:executing_only_requires_call` before anything
runs.

```elixir
MyApp.ApiKey
|> Ash.Changeset.for_create(:issue, %{label: "integration", request_key: request_key}, actor: actor)
|> AshOnetime.deliver()
|> case do
  {:ok, api_key, %AshOnetime.Delivery{outcome: :executed, values: %{secret: secret}}} ->
    show_once(api_key, secret)

  {:ok, api_key, %AshOnetime.Delivery{outcome: outcome}} when outcome in [:replayed, :recovered] ->
    # The key ran before. Its value may have been delivered or lost before delivery.
    already_issued(api_key)

  {:error, error} ->
    handle(error)
end
```

- `:executed` carries every declared value; `:replayed` and `:recovered` carry none. A replay
  is also visible through `AshOnetime.replayed?/1`.
- Call `deliver/2` outside any transaction. Inside one it is refused with
  `:executing_only_in_transaction` before anything runs, because a transaction it does not
  own could roll back after the value was returned.
- A value opens only when the store confirms committed completion for this call's claim
  and attempt.
  A missing or uncertain completion returns `:executing_only_lost` with no value, even
  if a hook reported success. Local transactional rollback undoes the local effect and
  claim, so a retry can execute and deliver a fresh value. An external peer can commit
  before the local rollback; retry then recovers the existing effect with no value.
  An unavailable completion read proves no absence: reconcile through external recovery.
- If a value is lost after its transaction commits, revoke the associated credential and
  reissue under a new key.

See [Security](../security/security-model.md#executing-only-values) for the guarantees and their limit, and
[Errors](../../reference/errors.md) for the codes.

## Hold an open operation record

A request can finish while the operation it opened continues. Set a hold at completion so
retries keep replaying the same record, even after its `retain_until` has passed. The hold
preserves both the claim and the response during maintenance. Nonce claims have no hold surface.
[Operation holds during maintenance](../operations/operations.md#operation-holds)

For transaction-owned admission:

```elixir
:ok = AshOnetime.Transaction.complete(admission, response_bytes, hold: operation_reference)
```

For an Ash action, implement `AshOnetime.Hold` and declare `hold MyApp.OperationHold` inside
its idempotency `protect` block:

```elixir
defmodule MyApp.OperationHold do
  @behaviour AshOnetime.Hold

  @impl true
  def reference(result, _context) do
    if result.status == :open, do: {:hold, result.operation_reference}, else: :none
  end
end
```

The callback receives the original action result and `%{resource: resource, action: action}`
inside completion. Return `:none` when the outcome is already settled in that action. A hold
and completion are written atomically, in the completing transaction, for both database and
external modes. Database-mode admission remains inside the action's transaction; action writes,
claim, payload, completion, and hold commit or roll back together. A replay does not call the
hold module or extend retention.

References are caller-chosen, valid UTF-8 binaries of 1..255 bytes without NUL. They must be
unique within the installation's logical partition; a UUID meets this requirement. Several
claims for the same operation may share a reference and are released together. Invalid
references or callback outcomes return typed `:invalid_request` errors.

**The caller must release the hold in the operation's settling transaction.** For the
transaction API, supply the exact installation and logical partition:

```elixir
{:ok, released_count} = AshOnetime.Transaction.release(MyApp.Repo,
  partition: logical_partition,
  prefix: schema_prefix,
  reference: operation_reference
)
```

`release/2` never begins or commits a transaction and requires READ COMMITTED. Unknown
references return `{:ok, 0}`. A rollback of the settling transaction leaves the hold in place.
Release clears the reference and extends `retain_until` to at least the release time plus
the claim's retention window, measured in elapsed seconds; it never shortens the deadline.
`response_retain_until` moves by the same amount, so the response keeps its own window
counted from release. With 24-hour retention and one-hour response retention, a released
claim replays for one hour and is kept for 24. When the claim's deadline was already later,
neither deadline moves, and a response already past its deadline expires at the next cleanup.

An Ash settling create, update, or destroy action can declare:

```elixir
change {AshOnetime.Changes.ReleaseHold, reference: :operation_reference}
# When the protected resource differs from the settling resource:
change {AshOnetime.Changes.ReleaseHold,
  reference: & &1.operation_reference, resource: MyApp.ProtectedOperation, action: :open}
```

The reference comes from the action's result record. The change resolves the installation
from the protected resource (default: the settling resource), the settling changeset's tenant
and data-layer context, and the type of action that placed the hold. This includes a trusted
data-layer schema override on a protected create. Set `action: :open` when the protected
resource's hold declarations resolve to multiple targets. DSL protections use the
installation's default logical partition.

The settling action must run in a READ COMMITTED transaction. Update actions using
the change must set `require_atomic? false` to run Ash's transactional hooks. Release
uses the settling changeset's timeout and obeys row security as the caller's role.

A settling action on another connection cannot release an uncommitted hold. Coordinate the
operation's lifecycle so settling happens after admission commits; a zero release count does
not establish that no operation is still committing. If a caller never releases, the records
are kept forever by design. Watch `AshOnetime.Store.held_backlog(target)` and the live doctor.

### Database guard boundary

The BEFORE DELETE guard refuses held claims with SQLSTATE `23514`, including DELETEs by the
table owner and a superuser, before checking retention or payload cardinality. Cleanup skips
held claims before the guard runs. Reap selects only processing rows fixed as local at insertion.

The claims and nonce DELETE guards fire ALWAYS. In replica mode they admit only a writer
that can SET ROLE to the relation owner; other writers face the full origin rules. Fact
append-only triggers still refuse mutations, including by trusted replica writers.
The guards do **not** stop `TRUNCATE`, `DROP`, or a privileged user disabling them. Holds are a
PostgreSQL-authoritative application invariant within that boundary, not protection against
administrative destruction.

## Retain the claim after its response

Set `response_retention` below `retention` when replay bytes should expire sooner. Response
expiry preserves the authoritative claim and fingerprint, clears its response locator and
sets `response_expired_at`. The cleanup step does this, so a same-key retry still replays the
stored bytes after `response_retain_until` until the next cleanup expires them. After that a
matching retry gets `:response_expired`; a different fingerprint still gets
`:key_reused_with_different_request`. Recovery by claim ID compares the deadline itself and
returns `:response_expired` as soon as it passes. Held responses do not expire. Claim cleanup
later removes a completed, unheld claim and its per-attempt outcomes. Unresolved external
processing claims survive all maintenance regardless of either deadline.
