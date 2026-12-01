<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Transaction-owned admission

Available from `ash_onetime` 1.1.0.

`AshOnetime.Transaction` is the public boundary for a host that already owns one authoritative
Ecto transaction. It applies the same PostgreSQL-authoritative idempotency and nonce semantics
without wrapping the host effect in an Ash action.

Admission and completion never start or commit a transaction. Those calls require an existing
PostgreSQL `READ COMMITTED` transaction; the deadline read can also run outside one. Admission, the host mutation, its audit record, and the
exact replay bytes therefore commit or roll back together.

## Idempotency

```elixir
alias AshOnetime.Transaction

MyApp.Repo.transaction(fn ->
  options = [
    operation: {MyApp.Management, :execute},
    partition: tenant_id,
    scope: principal_id,
    key: idempotency_key,
    fingerprint: :crypto.hash(:sha256, canonical_request_bytes),
    retention_seconds: 86_400,
    codec: "myapp.management-response.v1"
  ]

  case Transaction.idempotency(MyApp.Repo, options) do
    {:execute, admission} ->
      exact_response_bytes = MyApp.Management.execute_and_encode!()
      :ok = Transaction.complete(admission, exact_response_bytes)
      # The claim's durable address — persist it for correlation / external
      # execute-recover peers (the one sanctioned accessor; Admission stays
      # opaque):
      claim_uuid = Transaction.claim_id(admission)
      {:fresh, exact_response_bytes, claim_uuid}

    {:replay, exact_response_bytes} ->
      {:replay, exact_response_bytes}

    {:error, error} ->
      MyApp.Repo.rollback(error)
  end
end)
```

The same partition/scope/key with a different fingerprint returns
`:key_reused_with_different_request`. A matching incomplete claim returns
`:request_in_progress`. Replay validates the stored codec and SHA-256 payload digest before
returning bytes.

## One-time nonce

```elixir
{:ok, verified_fact} =
  AshOnetime.Verified.new(
    key: nonce,
    issued_at: signed_created_at,
    expires_at: signed_expires_at,
    verifier_id: "management-gateway"
  )

# new/1 validates at mint time and never raises: a bad fact returns
# {:error, reason} here. Match it only when the signed timestamps are yours
# to trust; otherwise branch on the tuple.

:ok =
  AshOnetime.Transaction.nonce(MyApp.Repo,
    operation: {MyApp.Management, :signed_request_nonce},
    partition: tenant_id,
    scope: credential_id,
    key: nonce,
    verified: [verified_fact],
    max_age: 300,
    retain_for: 664,
    clock_skew: 0
  )
```

Every verified fact must carry the exact nonce key. A collision returns
`:nonce_already_used`. The nonce spend rolls back when the caller transaction rolls back.
Optional `retain_for` (seconds) retains the claim beyond `max_age` without widening acceptance.
It must be at least `max_age`; `retain_for + clock_skew` is bounded by 2,147,483,647 seconds.
Omitting it preserves 1.5.0 behavior. Read the stored deadline with
`Transaction.nonce_retention_deadline/2` using operation, partition, scope, key, and optional
prefix. The read returns `{:ok, datetime}`, `:not_found`, or a typed error and needs no
transaction. See the [executable retention example](../strategies/one-time-nonces.md#retain-claims-longer-than-proof-acceptance).

## Authority identity

- `operation` is a local `{module, action}` atom pair. It is domain-separated and hashed; it is
  not caller input.
- `partition` isolates tenant or authority-plane ownership in one store installation.
- `scope` identifies the principal or credential authority within that partition.
- `key` is the idempotency key or nonce within that scope.
- `fingerprint` is an exact 32-byte digest supplied by the host's canonical request boundary.

`partition`, `scope`, and `key` are nonempty bounded UTF-8 binaries with no NUL bytes. Options
are closed: unknown or duplicate keys fail with `:invalid_request`. The optional `prefix`
selects an existing PostgreSQL schema; it does not replace logical partitioning.

## Installation and upgrade

Fresh install migrations include logical partitions. Existing v1.0 installations run:

```sh
mix ash_onetime.gen.logical_partitions --repo MyApp.Repo
mix ecto.migrate
```

The upgrade backfills existing rows to `global`. Its down migration refuses while non-global
claims or payloads exist, preventing a rollback from merging distinct authorities. See
[Upgrading](../operations/upgrading.md) and [Operations](../operations/operations.md).

## Operation holds

`Transaction.complete(admission, bytes, hold: reference)` atomically retains the completed
claim while the caller's operation is open. References are valid 1..255-byte UTF-8 binaries
without NUL and unique within the installation's logical partition. A UUID is suitable.

In the caller's READ COMMITTED settling transaction, call
`Transaction.release(repo, partition: partition, prefix: prefix, reference: reference)`.
It starts no transaction, obeys the caller's row security, and returns `{:ok, count}` (zero
for an unknown reference). It clears every visible matching hold in that partition and keeps
at least the full retention window from release. Rollback preserves the hold. A settling
transaction cannot release an uncommitted hold on another connection; coordinate lifecycle
ordering with admission's commit.

If the caller never releases, records remain forever by design. Monitor `Store.held_backlog/1`
and the live doctor. See [Idempotency](../strategies/idempotency.md#keep-an-open-operations-record) for the
Ash-native change and the DELETE guard's administrative boundary, and
[Upgrading](../operations/upgrading.md#v1100--operation-holds-november-13-2026) for existing installations.
