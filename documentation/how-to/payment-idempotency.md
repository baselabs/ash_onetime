<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Payment idempotency

Protect a local charge record so retries for the same account and request key reuse its
stored result. For a charge submitted to a payment provider, use the provider's idempotency
and recovery APIs through an [external-effect adapter](../topics/admission/external-effects.md).

Add the resource to your billing domain and apply the AshPostgres migration for its table.

```elixir
defmodule MyApp.ChargeResult do
  @behaviour AshOnetime.ResponseClassifier

  @impl true
  def classify(charge, _context), do: {:store, charge}
end

defmodule MyApp.Charge do
  use Ash.Resource,
    domain: MyApp.Billing,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  postgres do
    table "charges"
    repo MyApp.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :account_id, :uuid, allow_nil?: false, public?: true
    attribute :amount, :integer, allow_nil?: false, public?: true
    attribute :status, :string, allow_nil?: false, public?: true
  end

  actions do
    create :charge do
      transaction? true
      accept [:account_id, :amount]
      change set_attribute(:status, "captured")
      argument :idempotency_key, :string, allow_nil?: false
    end
  end

  onetime do
    install MyApp.Onetime

    protect :charge do
      strategy :idempotency
      scope [{:attribute, :account_id}, {:static, "charge"}]
      key {:client, :idempotency_key}
      fingerprint attributes: [:amount, :account_id]
      response AshOnetime.Codec.Resource,
        fields: [:id, :amount, :status],
        classify: MyApp.ChargeResult
      retention {24, :hour}
    end
  end
end
```

Pass the validated client key and the authorized account ID to the action.

```elixir
alias MyApp.Charge

# The client's Idempotency-Key is passed as an action argument.
changeset =
  Ash.Changeset.for_create(Charge, :charge, %{
    account_id: account_id,
    amount: 500,
    idempotency_key: request_key
  })

case Ash.create(changeset) do
  {:ok, charge} ->
    {:ok, charge, AshOnetime.replayed?(charge)}

  {:error, error} ->
    case AshOnetime.Error.code(error) do
      :key_reused_with_different_request -> {:conflict, "idempotency key reused with a different payload"}
      # A concurrent request for the same key is mid-flight.
# rule:charge-recipe-error-fallback
      :request_in_progress -> {:conflict, "a request for this key is already processing"}
      _code -> {:error, error}
    end
end
```

The two conflict branches describe retry behavior. Other failures keep their typed error
for your application's handler; the [shared HTTP helper](phoenix.md#share-one-sanitized-error-mapper)
maps the remaining codes to safe public responses.
