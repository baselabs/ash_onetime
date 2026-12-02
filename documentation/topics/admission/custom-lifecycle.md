<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Custom lifecycle callbacks

Declare replay safety for custom Ash changes, validations, and preparations on protected
actions. The action can return a stored response while lifecycle callbacks still run.
The library validates their declarations during resource compilation.

## Callback declarations

Implement `AshOnetime.ReplaySafety` for a custom module-based change, validation, or
preparation on an idempotent action. The transformer calls `replay_safety/1` and
`replay_capabilities/1` during compilation. Extract inline lifecycle functions into
a module so the declarations are available. Use Ash's supported built-ins directly.

| Mode | Runtime behavior | Capabilities |
| --- | --- | --- |
| `:pure` | Read or transform the subject without observable effects. | `notifications: false`, `effects: false`, `around_action: false`, `marker: :unused` |
| `:replay_aware` | Check the replay marker and suppress or adapt effects on replay. | Declare both boolean effect flags, `around_action: false`, and `marker: :consumed`. |

The runtime check belongs in your callback. The declaration verifies the capability
shape during compilation.

## Relationships and caller hooks

Caller-installed hooks can run on replay. AshOnetime clears pending relationship writes and
refuses new ones with `:replay_relationship_change`. The replay transaction rolls back
even with `rollback_on_error?: false`. The DSL rejects managed relationships and
`relate_actor` on protected actions.

Use [Transaction-owned admission](transaction-owned-admission.md) if a caller-owned
effect must run only in the admitted branch. See [Replay results](../strategies/replay.md)
for the marker available on returned records.

## Pure change

A change that assigns a currency on the changeset is pure.

```elixir
defmodule MyApp.Changes.SetCurrency do
  use Ash.Resource.Change
  @behaviour AshOnetime.ReplaySafety

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.change_attribute(changeset, :currency, opts[:to])
  end

  @impl AshOnetime.ReplaySafety
  def replay_safety(_opts), do: :pure

  @impl AshOnetime.ReplaySafety
  def replay_capabilities(_opts) do
    %{notifications: false, effects: false, around_action: false, marker: :unused}
  end
end
```

Use it on the protected action like any change:

```elixir
actions do
  create :charge do
    change {MyApp.Changes.SetCurrency, to: :usd}
    # ...your idempotency key argument, validation, etc.
  end
end
```

## Replay-aware change

Use a replay-aware change to write an audit row during fresh execution. Implement
the ledger write in the same repository and transaction, returning `:ok` or
`{:error, error}`.

```elixir
defmodule MyApp.Changes.RecordChargeLedger do
  use Ash.Resource.Change
  @behaviour AshOnetime.ReplaySafety
  alias AshOnetime.Admission

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn final_changeset, result ->
      # Skip the ledger write on a stored-response replay.
      if Admission.replay?(final_changeset) do
        {:ok, result}
      else
        with :ok <- MyApp.Ledger.record_charge(result, opts[:ledger_key]), do: {:ok, result}
      end
    end)
  end

  @impl AshOnetime.ReplaySafety
  def replay_safety(_opts), do: :replay_aware

  @impl AshOnetime.ReplaySafety
  def replay_capabilities(opts) do
    %{
      notifications: Keyword.get(opts, :notify?, false),
      effects: true,
      around_action: false,
      marker: :consumed
    }
  end
end
```

Put claim-owned database writes in `after_action` so they roll back with the action.
Keep the replay check in the hook that performs the effect. For delivery after commit,
write to a [transactional outbox](../../how-to/transactional-outbox.md). AshOnetime owns
the around-action hook.

## Nonce actions

A custom change on a nonce action declares `replay_capabilities/1` with
`around_action: false`. Nonce admission consumes a proof without storing a response.

## Compile errors

| Message | Action |
| --- | --- |
| `must export replay_safety/1` | Implement the replay mode for an idempotent action. |
| `must export replay_capabilities/1` | Return the four-key capability map. |
| `declares notification/effect capabilities incompatible with :pure` | Use a pure callback or declare replay-aware handling and perform the check. |
| `must consume the replay marker and declare closed capabilities` | Consume the marker in the hook and set `marker: :consumed`. |
| `declares an additional around-action boundary` | Use an action hook and declare `around_action: false`. |
| `inline lifecycle callbacks cannot declare replay safety` | Move the callback to a module with the behavior. |
