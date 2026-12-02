<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Replay results

Use `AshOnetime.replayed?/1` to distinguish a replayed Ash record from a result produced
by a tracked execution. Read the signal on the action's return value before reloading it.

| Value | Meaning |
| --- | --- |
| `true` | A stored idempotent result was returned. |
| `false` | A tracked action ran, including a record-returning nonce action. |
| `nil` | The result has no replay marker. |

```elixir
case Ash.create(changeset) do
  {:ok, record} -> {:ok, record, AshOnetime.replayed?(record)}
  {:error, error} -> {:error, error}
end
```

## Results without a marker

Untracked execution and unprotected results have no marker. Primitive values such as
integers and strings have nowhere to store one. A generic action returning an Ash
resource struct can carry it. The marker exists only on the action result and
disappears when you load the record again.

A transport can add a replay response header when the signal is `true`. Treat `nil`
as unavailable. See [Phoenix integration](../../how-to/phoenix.md).

## Relationships and hooks

The library clears pending relationship writes before replay, including relationships
managed by the caller and belongs-to inputs. If a later hook adds a relationship
change, replay returns `:replay_relationship_change`. Replay errors roll back writes
even when Ash receives `rollback_on_error?: false`.

Caller-installed hooks may still run. For declared hooks, see
[Custom lifecycle callbacks](../admission/custom-lifecycle.md). To run a larger
caller-owned effect only when PostgreSQL grants execution, use
[Transaction-owned admission](../admission/transaction-owned-admission.md).
