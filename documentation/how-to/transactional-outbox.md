<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Transactional outbox

Store an outbox entry in the same PostgreSQL transaction as its admission claim. Use
this pattern when a worker should deliver a notification only after the insertion commits.

## Protected outbox entry

The outbox insert is itself the protected local effect. When your action also changes
other records, perform those writes in the same repository and transaction. A worker
delivers from committed rows.

```elixir
defmodule MyApp.OutboxResult do
  @behaviour AshOnetime.ResponseClassifier

  @impl true
  def classify(entry, _context), do: {:store, entry}
end

defmodule MyApp.OutboxEntry do
  use Ash.Resource,
    domain: MyApp.Notifications,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  postgres do
    table "notification_outbox"
    repo MyApp.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :account_id, :uuid, allow_nil?: false, public?: true
    attribute :payload, :map, allow_nil?: false
    attribute :delivered_at, :utc_datetime_usec
    create_timestamp :inserted_at
  end

  actions do
    defaults [:read]

    create :enqueue do
      transaction? true
      argument :request_key, :string, allow_nil?: false
      accept [:account_id, :payload]
    end
  end

  onetime do
    install MyApp.Onetime

    protect :enqueue do
      strategy :idempotency
      scope [{:attribute, :account_id}]
      key {:client, :request_key}
      fingerprint attributes: [:account_id, :payload]
      response AshOnetime.Codec.Resource, fields: [:id], classify: MyApp.OutboxResult
      retention {24, :hour}
    end
  end
end
```

Make `:payload` public if your Ash input interface requires public attributes. Restrict
access to the enqueue, read, and settlement actions with application policies. Keep payload
and delivery status out of the replay field list.

## Delivery and deduplication

- Select undelivered entries and give each delivery a stable receiver key. Record delivery
  only after the receiver acknowledges it.
- Expect the worker to repeat delivery if it stops before recording the acknowledgment.
  The receiver must deduplicate using the delivery key.
- A replay returns the original outbox ID. To read current delivery status, use the normal
  authorized read action.
- A request after claim cleanup can insert a new row. Use a durable business event ID at
  the receiver when deduplication must survive claim cleanup.

If application code already owns the authoritative transaction, use
[transaction-owned admission](../topics/admission/transaction-owned-admission.md)
and write the outbox inside its execute branch. When the protected action itself calls a
remote service, use [external effects and recovery](../topics/admission/external-effects.md).
