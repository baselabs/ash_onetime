<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# AshOnetime

[![Work](https://github.com/baselabs/ash_onetime/actions/workflows/work.yml/badge.svg)](https://github.com/baselabs/ash_onetime/actions/workflows/work.yml)
[![CI](https://github.com/baselabs/ash_onetime/actions/workflows/ci.yml/badge.svg)](https://github.com/baselabs/ash_onetime/actions/workflows/ci.yml)
[![Hex version](https://img.shields.io/hexpm/v/ash_onetime.svg)](https://hex.pm/packages/ash_onetime)
[![HexDocs](https://img.shields.io/badge/docs-HexDocs-purple)](https://hexdocs.pm/ash_onetime/)
[![REUSE](https://api.reuse.software/badge/github.com/baselabs/ash_onetime)](https://api.reuse.software/info/github.com/baselabs/ash_onetime)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/license/MIT)

AshOnetime is an [Ash Framework](https://hexdocs.pm/ash/) extension for transactional
PostgreSQL actions that need safe retries or one-time proof consumption. Declare the strategy,
the scope, and the key on each protected action.

This development version is unpublished, and [HexDocs](https://hexdocs.pm/ash_onetime/) covers the published release.

## Guarantees

- Idempotency executes a local effect once per scoped key and replays its stored result
  until its response retention ends; the claim keeps refusing a second execution until its
  own retention ends. A different request under the same key fails. An action that declares
  `on_definite_store_failure :execute_untracked` trades this guarantee for availability:
  it runs without a claim when a connection checkout fails before anything reaches
  PostgreSQL ([failure direction](documentation/topics/strategies/idempotency.md#failure-direction)).
- One-time nonce protection consumes a verified proof and refuses reuse. It fails closed
  when PostgreSQL cannot confirm admission.
- The PostgreSQL uniqueness constraint decides concurrent admission. An optional cache
  can serve response bytes after PostgreSQL admits a replay.
- Context boundaries append facts only if the matching context has stayed unchanged
  since the caller read it.

## Installation

In an AshPostgres project with Igniter, install the package.

```sh
mix igniter.install ash_onetime --repo MyApp.Repo --role-config my_app:maintenance_role
```

Apply the migration and supervise an `AshOnetime.Install` that reads the same deployment
role configuration. Schedule `mix ash_onetime.maintain` or use
`AshOnetime.Oban.MaintenanceWorker` as described in
[Operations](documentation/topics/operations/operations.md#install-and-schedule-maintenance).

## Idempotency example

Add `AshOnetime.Resource` to a transactional AshPostgres resource. This block protects an
existing `:create_order` action that accepts `:account_id` and `:quantity` and declares
a `:request_key` argument. The tutorial defines the resource and classifier.

```elixir
onetime do
  install MyApp.Onetime

  protect :create_order do
    strategy :idempotency
    scope [{:attribute, :account_id}]
    key {:client, :request_key}
    fingerprint attributes: [:account_id, :quantity]
    response AshOnetime.Codec.Resource,
      fields: [:id, :account_id, :quantity],
      classify: MyApp.OrderResult
    retention {24, :hour}
  end
end
```

Read the replay signal from a successful record. Keep the typed package code and the
original error for your application's error handling.

```elixir
case Ash.create(changeset) do
  {:ok, order} -> {:ok, order, AshOnetime.replayed?(order)}
  {:error, error} -> {:error, AshOnetime.Error.code(error), error}
end
```

## Tutorials

- [First protected action](documentation/tutorials/get-started-with-ash-onetime.md)
- Livebooks for [idempotency](documentation/livebooks/idempotency.livemd),
  [one-time nonces](documentation/livebooks/nonces.livemd),
  [external recovery](documentation/livebooks/external-recovery.livemd), and
  [context boundaries](documentation/livebooks/context-boundary.livemd)

## Topics

- [What is AshOnetime?](documentation/topics/about/what-is-ash-onetime.md) and
  [Frequently asked questions](documentation/topics/about/faq.md)
- [Idempotency](documentation/topics/strategies/idempotency.md),
  [One-time nonces](documentation/topics/strategies/one-time-nonces.md),
  [Tokens and key custody](documentation/topics/strategies/tokens.md), and
  [Replay results](documentation/topics/strategies/replay.md)
- [Context boundaries](documentation/topics/admission/context-boundary.md),
  [Transaction-owned admission](documentation/topics/admission/transaction-owned-admission.md),
  [External effects and recovery](documentation/topics/admission/external-effects.md), and
  [Custom lifecycle callbacks](documentation/topics/admission/custom-lifecycle.md)
- [Operations](documentation/topics/operations/operations.md),
  [Maintenance](documentation/topics/operations/maintenance.md),
  [Telemetry](documentation/topics/operations/telemetry.md), and
  [Upgrades](documentation/topics/operations/upgrading.md)
- [Row-level security](documentation/topics/operations/row-level-security.md)
- [Security model](documentation/topics/security/security-model.md) and
  [Security policy](SECURITY.md)

## How-to

- [Integration recipes](documentation/how-to/integration-recipes.md)
- [Payment idempotency](documentation/how-to/payment-idempotency.md) and
  [Webhook deduplication](documentation/how-to/webhook-deduplication.md)
- [Single-use redemption links](documentation/how-to/single-use-redemption-links.md) and
  [Transactional outbox](documentation/how-to/transactional-outbox.md)
- [Phoenix integration](documentation/how-to/phoenix.md) and
  [Operational runbooks](documentation/how-to/operational-runbooks.md)

## Reference

- [Resource DSL](documentation/reference/resource-dsl.md) and
  [Resource DSL cheat sheet](documentation/dsls/DSL-AshOnetime.Resource.md) and
  [Install DSL cheat sheet](documentation/dsls/DSL-AshOnetime.Install.md)
- [Error codes and HTTP status](documentation/reference/errors.md)
- [Usage rules](usage-rules.md) and [Changelog](CHANGELOG.md)

## Compatibility

See [Compatibility and security floors](documentation/topics/security/compatibility-and-security-floors.md) for supported runtimes and dependencies.

## License

MIT. Copyright 2026 BaseLabs Holdings LLC.
