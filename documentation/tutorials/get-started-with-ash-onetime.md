<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# First protected action

Install AshOnetime and protect an order creation action in an existing AshPostgres
application. Run the action twice with the same key to see a stored replay.

## Installation

Check the [compatibility requirements](../topics/security/compatibility-and-security-floors.md).
Set Ash's string-length convention in your application configuration if it has none.

```elixir
config :ash, default_string_length_count: :codepoints
```

With Igniter in your project, install the package.

```sh
mix igniter.install ash_onetime --repo MyApp.Repo --role-config my_app:maintenance_role
```

The installer imports AshOnetime's formatter configuration and generates the admission
migration. Populate `:my_app, :maintenance_role` in `config/runtime.exs` from your
deployment's `MY_APP_DATABASE_MAINTENANCE_ROLE` setting. Apply the generated migration
with `mix ecto.migrate` using the installation owner's connection.
Pass `--resource MyApp.Order` to the installer to scaffold the declaration for an
existing resource.

## Declare and schedule maintenance

Declare the installation for the Repo and schema. Add `MyApp.Onetime` to your
application's supervision tree after `MyApp.Repo`. For this walkthrough, connect
the running Repo as the configured maintenance role or a login that inherits it.

```elixir
defmodule MyApp.Onetime do
  use AshOnetime.Install, otp_app: :my_app

  install do
    repo MyApp.Repo
    prefix "public"
    maintenance_role {:config, :my_app, :maintenance_role}
  end

  maintenance do
    runner :external
  end
end
```

Run this command using the maintenance connection, then schedule it every hour.

```sh
mix ash_onetime.maintain --install MyApp.Onetime
```

With Oban, use `runner :oban` instead. Start Oban before the install and apply
`AshOnetime.Oban.config([MyApp.Onetime], oban_config)` to schedule
`AshOnetime.Oban.MaintenanceWorker`. If request nodes use a separate database login,
configure it as a status reader in both the migration and the install. See
[Install and schedule maintenance](../topics/operations/operations.md#install-and-schedule-maintenance).

## Order resource

Use your application's domain and repo. Add the resource to the domain and generate
and apply its usual AshPostgres migration for the `orders` table.

```elixir
defmodule MyApp.OrderResult do
  @behaviour AshOnetime.ResponseClassifier

  @impl true
  def classify(order, _context), do: {:store, order}
end

defmodule MyApp.Order do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  postgres do
    table "orders"
    repo MyApp.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :account_id, :uuid, allow_nil?: false, public?: true
    attribute :quantity, :integer, allow_nil?: false, public?: true
  end

  actions do
    defaults [:read]

    create :create_order do
      transaction? true
      accept [:account_id, :quantity]
      argument :request_key, :string, allow_nil?: false
    end
  end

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
end
```

Supply the account ID from trusted application context and authorize the action as usual.
The scope separates claims by account. The fingerprint binds the accepted attributes, and
the response declaration sets the fields available on replay. See [Idempotency](../topics/strategies/idempotency.md)
for how to choose these boundaries.

## First execution and replay

Run this in your application with the authorized account ID in `account_id`.

```elixir
create_order = fn quantity ->
  MyApp.Order
  |> Ash.Changeset.for_create(:create_order, %{
    account_id: account_id,
    quantity: quantity,
    request_key: "example-order-1"
  })
  |> Ash.create()
end

{:ok, first} = create_order.(2)
false = AshOnetime.replayed?(first)

{:ok, replay} = create_order.(2)
true = AshOnetime.replayed?(replay)
true = first.id == replay.id

{:error, conflict} = create_order.(3)
:key_reused_with_different_request = AshOnetime.Error.code(conflict)
```

In a caller that also receives nonce errors, handle the known outcomes and pass other
errors through intact.

```elixir
case Ash.create(changeset) do
  {:ok, record} ->
    {:ok, record, AshOnetime.replayed?(record)}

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

See [Replay results](../topics/strategies/replay.md) for the meaning of each replay signal and
[Error codes and HTTP status](../reference/errors.md) for transport handling.

## Next steps

- Use [one-time nonces](../topics/strategies/one-time-nonces.md) when a verified proof must
  be consumed once.
- Follow the [payment](../how-to/payment-idempotency.md) and
  [webhook](../how-to/webhook-deduplication.md) recipes for other key and scope designs.
- Try the Livebooks on PostgreSQL: [idempotency](../livebooks/idempotency.livemd),
  [one-time nonces](../livebooks/nonces.livemd),
  [external recovery](../livebooks/external-recovery.livemd), and
  [context boundaries](../livebooks/context-boundary.livemd).
