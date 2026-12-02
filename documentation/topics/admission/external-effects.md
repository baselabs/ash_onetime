<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# External effects and recovery

Protect a remote effect when its peer supports stable operation keys and authoritative
outcome lookup. Use an `AshOnetime.ExternalEffect` adapter to join the peer's contract
with the local PostgreSQL claim and response.

## Adapter contract

Declare `external_effect MyApp.PaymentPeer` on an idempotency protection. Both callbacks
receive the committed claim UUID. Pass it unchanged to the peer's execute and lookup APIs.

| Callback | Result | Meaning |
| --- | --- | --- |
| `execute/3` | `{:ok, peer_result}` | The peer completed the operation. |
| `execute/3` | `{:error, :outcome_unknown}` | Look up the effect by the same key. |
| `recover/3` | `{:ok, peer_result}` | A durable result was found. Finalize it locally. |
| `recover/3` | `:absent` | The authoritative peer proves the operation did not occur. |
| `recover/3` | `:unknown` | There is insufficient evidence to finalize or execute again. |

The peer must deduplicate the operation key even across sequential requests. Use an
atomic claim on receipt when implementing that surface. A timeout, authentication
failure, malformed response, or a negative answer from a cache or replica is
`:unknown`. Return `:absent` only when the authoritative lookup proves absence.

The adapter supplies the deadline for each peer call. Both callbacks run inside the
caller's open PostgreSQL transaction and hold its connection. Disable transport-level
automatic retries unless they preserve the same operation key and meet the peer's
idempotency contract.

```elixir
defmodule MyApp.PaymentPeer do
  @behaviour AshOnetime.ExternalEffect

  @impl true
  def execute(operation_key, subject, context) do
    case MyApp.Payments.capture(operation_key, subject, context, timeout: 5_000) do
      {:ok, receipt} -> {:ok, receipt}
      _other -> {:error, :outcome_unknown}
    end
  end

  @impl true
  def recover(operation_key, %AshOnetime.RecoveryInput{} = input, context) do
    case MyApp.Payments.lookup_authoritative(operation_key, input, context, timeout: 5_000) do
      {:ok, receipt} -> {:ok, receipt}
      :absent -> :absent
      _other -> :unknown
    end
  end
end
```

Implement the two `MyApp.Payments` functions against your peer. The lookup must work
without a current action subject for claim-ID recovery. The protected action can read
a successful peer result with `AshOnetime.ExternalEffect.result/1` and the stable key
with `AshOnetime.ExternalEffect.operation_key/1`.

## Execution and retries

1. PostgreSQL commits a processing claim and its recovery point before the peer call.
2. The caller takes a claim lock and executes the peer effect. A concurrent caller
   waits up to `external_lock_timeout_ms` (default 2,000 ms, maximum 25,000 ms). A
   contended lock returns `:request_in_progress`.
3. A processing retry recovers the effect first. Proven absence authorizes a retry under
   the same operation key. A proven result goes straight to local finalization.
4. Local finalization and the response commit together. A completed retry replays the
   stored response. A failed local finalization leaves the processing claim to recover.

An ambiguous execute triggers recovery immediately in the same transaction. A known
result finalizes the effect. Proven absence returns `:external_effect_unavailable` and
records the attempt as absence-proven without looping. An unknown result returns
`:outcome_unknown` and holds the recovery point. If the library cannot write the
outcome record, the processing claim still needs reconciliation.

Size the action transaction and the repository pool for the commit worker's separate
checkout, claim-lock wait, peer deadlines, and finalization. An ambiguous execute
can consume two peer deadlines. Caller-owned changeset SQL uses the changeset timeout.
The committed-claim worker has its own 30-second deadline.

## Values for the executing caller

For a protection with `executing_only`, `execute/3` returns
`{:ok, peer_result, values}`. Each declared name maps to a binary of at most 64 KiB.
Recovery returns the peer result without those values. See
[Executing-only values](../strategies/idempotency.md#values-only-the-executing-caller-receives).

## Recovery by claim ID

Declare a generic Ash action using `AshOnetime.Recovery.Run`, with a `:uuid` argument
named `claim_id` and `allow_nil?: false`. Return an `AshOnetime.Recovery.Result`. Bind
the action and your `AshOnetime.RecoveryContext` module in the protection's `recovery` block.

An optional `pending` action uses `AshOnetime.Recovery.Pending` and returns an
`AshOnetime.Recovery.Page`. It takes a non-null `:integer` argument named `limit` with
`min: 1` and `max: 100` constraints, and a `:string` argument named `after`. Set
`transaction? true` on both actions and pass `protection: :capture` to their runners
when `:capture` is the protected action.

`AshOnetime.recover_claim/4` runs the declared action with Ash authorization. The
library checks the stored ownership and trusted tenant before admitting an attempt.

`AshOnetime.Recovery.state/4` reads the ledger without contacting the peer or admitting
another attempt. Use `AshOnetime.Recovery.pending/3` to scan a bounded window of up to
`limit` claims (default 25). Pass the page's opaque `next` cursor as `after`, even when
`ids` is empty. The cursor is scoped to the operation and tenant. Its anchor can age out
of retention.

```elixir
opts = [actor: actor, tenant: tenant]
{:ok, page} = AshOnetime.Recovery.pending(MyApp.Charge, :capture, opts)
{:ok, current} = AshOnetime.Recovery.state(MyApp.Charge, :capture, claim_id, opts)
{:ok, recovered} = AshOnetime.recover_claim(MyApp.Charge, :capture, claim_id, opts)
```

Use `AshOnetime.RecoveryContext.capture/2` to record the minimum ownership and context
facts needed for recovery, including the actor's stable owner identifier. The binding
digest covers those captured facts, the tenant, and the admitted response contract.
Keep secrets out of the binding. Use `authorize/2` to verify ownership against the
current actor and `finalize/3` to finish the local effect.

For an actor allowed to run recovery, an undeclared recovery protection and an
absent or invisible claim all return `:claim_not_found`. Ash can refuse access to
a declared recovery action before any claim lookup. That distinction reflects the
resource's compile-time recovery declarations.

The ledger uses the protected action's physical schema and the resource's declared Repo.
Creates and generic effects honor a data-layer schema override. Updates and destroys
use the context tenant or configured schema selected by AshPostgres. Recovery
accepts actor, tenant and shared data-layer context through Ash scope options. Outside
a caller transaction, recovery honors any trusted instance of the declared Repo.
Inside a caller transaction, the selected instance must hold that transaction.
Selecting a different instance in a transaction or selecting an instance started
by another Repo module returns `:invalid_request` before recovery reads a claim.
The caller, grant, and outcome connections all use the selected instance.

The adapter's `recover/3` receives `AshOnetime.RecoveryInput` with the admitted binding
and current attempt. A proven result can complete through the application action that
finalizes the effect. An absent peer result records `:absent_proven` for this attempt.
An unknown result or a failed finalization leaves the claim open. Only an original-key
retry can proceed from proven absence to execution.

The ledger reports `:unresolved`, `:held`, `:absent_proven`, or `:finalized`. A completed
claim takes precedence over attempt outcomes. A successful recovery of a finalized claim
returns its stored response projection while a state read omits it. See the
[reconciliation example](../../livebooks/external-recovery.livemd) and
[ADR 0015](https://github.com/baselabs/ash_onetime/blob/f920b1a81bcf2d0a64f25ffdba03916b69269b0c/docs/adr/0015-claim-recovery-and-delivery.md).

## Response retention and holds

Completed claims use the same [response lifetime](../strategies/idempotency.md#retain-the-claim-after-its-response)
and [operation holds](../strategies/idempotency.md#keep-an-open-operation-s-record)
as local idempotency. Completion commits the hold and stored response together.
Processing external claims remain recovery points until finalization. See
[Maintenance](../operations/maintenance.md) for their retention rules.
