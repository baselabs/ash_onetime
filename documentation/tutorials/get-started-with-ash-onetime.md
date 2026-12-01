<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Getting started

`ash_onetime` targets Elixir `~> 1.20` (tested on 1.20.5; the requirement admits later 1.x
releases and excludes 2.0 or newer), Erlang/OTP 28 or 29, Ash `>= 3.38.1 and < 4.0.0`,
AshPostgres `~> 2.15 and >= 2.15.2`, DBConnection `~> 2.10 and >= 2.10.3`, Postgrex
`~> 0.22 and >= 0.22.4`, and PostgreSQL 17 and 18. Work and qualification run the whole suite
on both PostgreSQL majors. Maintenance uses `MAINTAIN`. This guide targets v2.0.0
(`{:ash_onetime, "~> 2.0.0"}`). See the
[release notes](../../CHANGELOG.md).

This version is in development and is not yet on Hex; use the [published release documentation on HexDocs](https://hexdocs.pm/ash_onetime/).

Ash 3.33 additionally requires every application to declare how it counts string
length; without this your resources fail to compile:

```elixir
config :ash, default_string_length_count: :codepoints
```

## Install

Add the dependency and install the PostgreSQL objects with Igniter:

```sh
mix igniter.install ash_onetime --repo MyApp.Repo
```

This imports `ash_onetime` into your `.formatter.exs`, writes the deterministic installation
migration, and offers optional Plug `~> 1.20 and >= 1.20.4` (`--with-plug`) and Oban
(`--with-oban`) dependencies.
Pass `--resource MyApp.MyResource` (repeatable) to wire `AshOnetime.Resource` into a resource
and scaffold a starter `onetime` block there in the same step. See [Operations](../topics/operations/operations.md)
for `--claims hash` partitioning, `--fact-tables` for context boundaries, and other
migration options.

Then run the migration:

```sh
mix ecto.migrate
```

## Protect your first action

Protection is declared per action on an AshPostgres resource. `AshOnetime.Resource` is an
opt-in extension — add it to each resource you want to protect, then declare a `protect` block
for each protected action. There is no default strategy and no global scope fallback: every
`protect` chooses `:idempotency` or `:one_time_nonce` and declares a nonempty scope.

```elixir
use Ash.Resource,
  domain: MyApp.Domain,
  data_layer: AshPostgres.DataLayer,
  extensions: [AshOnetime.Resource]

onetime do
  protect :charge do
    strategy :idempotency
    scope [{:attribute, :account_id}, {:static, "charge"}]
    key {:client, :idempotency_key}
    fingerprint arguments: [:amount], attributes: [:account_id]
    # `arguments:` binds action arguments; `attributes:` binds resource attributes. Bind both
    # to every input that changes the effect — see Recipes for runnable resource shapes.
    response MyApp.ChargeCodec, fields: [:id, :status], classify: MyApp.ChargeClassifier
    retention {24, :hour}
  end

  protect :redeem do
    strategy :one_time_nonce
    scope [{:tenant, MyApp.TenantScope}, {:static, "redeem"}]
    key {:verified, :proof, MyApp.RedemptionVerifier}
    window max_age: {10, :minute}, clock_skew: {15, :second}
  end
end
```

### DPoP replay fencing (`commit: :independent`)

By default a nonce spend commits inside the action's transaction, so an action-body failure
rolls the spend back — correct for a single-use authenticator whose retry bears a fresh proof.
For [RFC 9449 (DPoP)](https://datatracker.ietf.org/doc/html/rfc9449#section-11.1) §11.1 replay
protection, set `commit: :independent` so the claim commits in its own transaction before the
body runs. A downstream failure then leaves the proof spent for the retention window, and a
retry with the same `jti` is rejected with `:nonce_already_used`:

```elixir
  protect :dpop_protected do
    strategy :one_time_nonce
    scope [{:tenant, MyApp.TenantScope}]
    key {:verified, :dpop_proof, MyApp.DPoPVerifier}
    window max_age: {5, :minute}, clock_skew: {30, :second}
    commit :independent
  end
```

The option is nonce-only (rejected on `:idempotency`) and default-off. See ADR-0003
(Independent-commit nonce) and the
[operations guide](../topics/operations/operations.md#dpop-replay-fence-operational-characteristics) for pool-sizing
notes — the independent-commit worker uses a second connection checkout per in-flight request.

Only AshPostgres actions with `transaction? true` can be protected. Read actions,
duplicate protections, unsafe replay hooks, unresolved scope/key references, reserved
verification inputs, and strategy-incompatible options fail during resource compilation
before the resource module loads. Idempotency requires a fingerprint, classified response,
and positive retention. One-time nonces accept only verified or minted key sources and have
no stored-response, external-effect, or configurable failure-direction surface.

See the generated [resource DSL reference](../dsls/DSL-AshOnetime.Resource.md) for the complete
option shape.

## Handle the result

A protected action's success carries a replayed-vs-fresh signal, and its failure carries a
typed `:code` that survives the Ash pipeline. Both are observable after `Ash.create/2` /
`Ash.run_action/2` returns:

```elixir
case Ash.create(changeset) do
  {:ok, record} ->
    # 201 on fresh execution (replayed? == false), 200 on retry (replayed? == true).
    status = if AshOnetime.replayed?(record), do: 200, else: 201

  {:error, error} ->
    case AshOnetime.Error.code(error) do
      :nonce_already_used -> {:conflict, "nonce was already used"}
      :key_reused_with_different_request -> {:conflict, "key reused with a different request"}
      :request_in_progress -> {:conflict, "request is already processing"}
# rule:getting-started-error-fallback
      _code -> {:error, error}
    end
end
```

`AshOnetime.replayed?/1` is tri-state: `true` (tracked replay), `false` (tracked fresh), or
`nil` (untracked execution, primitive-return action, or unprotected — see
[Replay](../topics/strategies/replay.md)). The full code→HTTP table is in [Errors](../reference/errors.md).

The example distinguishes common conflicts and passes other failures to your application's
error handler with their typed details intact. Before sending an HTTP response, use the
[complete, safe mapping in the Phoenix guide](../how-to/phoenix.md#share-one-sanitized-error-mapper); never
render an exception's diagnostic message to the client.

## Where to next

- [Idempotency](../topics/strategies/idempotency.md) and [One-time nonces](../topics/strategies/one-time-nonces.md) — the two
  strategies in depth.
- [External effects and recovery](../topics/admission/external-effects.md) — committing side effects safely.
- [Security model](../topics/security/security-model.md) — authority, fail-closed behavior, and the guarantees.
- [Livebook notebooks](../livebooks/idempotency.livemd) — run each strategy end-to-end in
  Livebook against a real PostgreSQL: [idempotency](../livebooks/idempotency.livemd),
  [nonces](../livebooks/nonces.livemd), [external recovery](../livebooks/external-recovery.livemd).

## Developing on `ash_onetime` itself

Contributors and library maintainers need the test database harness documented in
[CONTRIBUTING.md](../../CONTRIBUTING.md). GitHub Actions starts the checked platform engine
through the shared PostgreSQL action; the compatibility lane uses the declared upstream
PostgreSQL 17 image. The suite fails closed unless `DATABASE_URL` points at its dedicated
database on a non-default loopback port and the server matches its lane's declaration.
Agents run the checks only on those hosted runners.
