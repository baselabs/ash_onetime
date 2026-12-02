# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime do
  @moduledoc """
  Protects transactional Ash actions with idempotency keys or one-time proofs.

  See [First protected action](../documentation/tutorials/get-started-with-ash-onetime.md).

  `ash_onetime` separates replay-safe idempotency from collision-rejecting one-time
  nonces. Protected actions must declare a strategy and an explicit scope.
  """

  @doc """
  Reports whether a protected-action result was a stored replay or a fresh execution.

  Returns:

    * `true` for a stored idempotent result.
    * `false` for a tracked execution, including a record-returning nonce action.
    * `nil` when the marker is absent, including primitive returns, untracked
      executions, and unprotected results.

  See [Replay results](../documentation/topics/strategies/replay.md).
  """
  @spec replayed?(term()) :: boolean() | nil
  def replayed?(%{__metadata__: metadata}) when is_map(metadata) do
    case metadata do
      %{ash_onetime: %{replayed: replayed}} when is_boolean(replayed) -> replayed
      _other -> nil
    end
  end

  def replayed?(_other), do: nil

  @doc """
  Runs a protected action that declares `executing_only` values and delivers those values
  to this caller, at most once.

  See [Executing-only values](../documentation/topics/strategies/idempotency.md#values-only-the-executing-caller-receives).

  `subject` is one changeset or action input already built for that action
  (`Ash.Changeset.for_create/4`, `for_update/4`, `for_destroy/4`,
  `Ash.ActionInput.for_action/4`). `opts` are the options of `Ash.create/2`,
  `Ash.update/2`, `Ash.destroy/2` or `Ash.run_action/2`. An update runs with
  `atomic_upgrade?: false`.

  Returns:

    * `{:ok, result, %AshOnetime.Delivery{}}`, or
      `{:ok, result, notifications, %AshOnetime.Delivery{}}` when Ash returns
      notifications. `result` is `nil` where Ash returns `:ok` (a generic action without a
      return type; a destroy without `return_destroyed?`).
    * `{:error, error}` with no values.

  The `AshOnetime.Delivery` outcome is `:executed` with every declared value,
  `:replayed` or `:recovered` with none. Only this caller can open the values: they are
  sealed when the producer returns them, to a key that exists only inside this call.

  Call it outside any transaction: inside one it is refused with
  `:executing_only_in_transaction` before anything runs, because that transaction could
  roll back after the value was returned. Refused with `:executing_only_refused` before
  anything runs: a bulk subject, a subject not built for its action, or a call Ash would
  run in another process.

  An `:executed` value opens only after Ash returned and the store holds the committed
  completion of this call's claim. A missing or uncertain completion returns
  `:executing_only_lost` with no value, even if a later hook reported success. Local
  transactional rollback undoes the local effect and claim, so a retry can execute and
  deliver a fresh value. An external peer can commit before the local rollback; retry
  then recovers the existing peer effect with no value. An unavailable completion read
  leaves the outcome uncertain. Reconcile through external recovery. If the committed
  effect's value is lost, revoke the associated credential and reissue under a new key.
  """
  @spec deliver(Ash.Changeset.t() | Ash.ActionInput.t(), keyword()) ::
          {:ok, term(), AshOnetime.Delivery.t()}
          | {:ok, term(), [Ash.Notifier.Notification.t()], AshOnetime.Delivery.t()}
          | {:error, term()}
  def deliver(subject, opts \\ []), do: AshOnetime.Delivery.deliver(subject, opts)

  @doc """
  Asks the peer to recover an existing external effect through the consumer's authorized
  recovery action. A proven result finalizes in the caller's transaction. Proven absence
  is recorded for this attempt. Poll the ledger with `AshOnetime.Recovery.state/4`.

  See [Recovery by claim ID](../documentation/topics/admission/external-effects.md#recovery-by-claim-id).
  """
  @spec recover_claim(module(), atom(), Ecto.UUID.t(), keyword()) ::
          {:ok, AshOnetime.Recovery.Result.t()} | {:error, term()}
  def recover_claim(resource, protection, claim_id, opts \\ []),
    do: AshOnetime.Recovery.recover_claim(resource, protection, claim_id, opts)

  @doc """
  Returns the input names reserved for trusted verification facts.

  Protected resources must reserve `:key`, `:issued_at`, `:expires_at`,
  `:verification_state`, and `:algorithm`. See the
  [resource DSL](../documentation/reference/resource-dsl.md).
  """
  def reserved_verification_inputs,
    do: [:key, :issued_at, :expires_at, :verification_state, :algorithm]
end
