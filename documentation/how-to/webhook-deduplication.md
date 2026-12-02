<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Webhook deduplication

Record authenticated webhook deliveries once per provider, endpoint, and event ID.
Use this pattern when a provider can redeliver the same event after a timeout.

Verify the provider signature before building the action input. Supply the provider and
endpoint from trusted routing context, and take the event ID from the verified message.
Add the resource to your domain and apply its AshPostgres migration.

```elixir
defmodule MyApp.WebhookResult do
  @behaviour AshOnetime.ResponseClassifier

  @impl true
  def classify(event, _context), do: {:store, event}
end

defmodule MyApp.WebhookEvent do
  use Ash.Resource,
    domain: MyApp.Integrations,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  postgres do
    table "webhook_events"
    repo MyApp.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :provider, :string, allow_nil?: false, public?: true
    attribute :endpoint_id, :uuid, allow_nil?: false, public?: true
    attribute :event_id, :string, allow_nil?: false, public?: true
    attribute :payload, :map, allow_nil?: false, public?: true
    attribute :processed, :boolean, default: false, public?: true
  end

  actions do
    create :ingest do
      transaction? true
      accept [:provider, :endpoint_id, :event_id, :payload]
      change set_attribute(:processed, true)
    end
  end

  onetime do
    install MyApp.Onetime

    protect :ingest do
      strategy :idempotency
      scope [{:attribute, :provider}, {:attribute, :endpoint_id}]
      key {:attribute, :event_id}
      fingerprint attributes: [:event_id, :payload]
      response AshOnetime.Codec.Resource,
        fields: [:id, :processed],
        classify: MyApp.WebhookResult
      retention {7, :day}
    end
  end
end
```

A matching delivery replays the stored record. A changed payload under the same event ID
returns `:key_reused_with_different_request`. Set retention to cover the provider's retry
horizon. Use a worker or a [transactional outbox](transactional-outbox.md) for delivery
outside the database transaction.
