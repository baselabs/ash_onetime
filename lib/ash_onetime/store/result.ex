# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store.Result do
  @moduledoc false

  alias AshOnetime.Store.Claim

  @enforce_keys [:status, :admission_dispatch, :transaction]
  defstruct [
    :status,
    :claim,
    :payload,
    :reason,
    :admission_dispatch,
    :transaction,
    :error,
    :previous_effect_state
  ]

  @type status :: :admitted | :collision | :processing | :complete | :complete_expired | :failure
  @type reason ::
          :invalid_request
          | :invalid_nonce_window
          | :not_in_transaction
          | :in_transaction
          | :unsupported_isolation
          | :install_mismatch
          | :checkout_unavailable
          | :missing_prefix
          | :outcome_unrecorded
          | :request_in_progress
          | :claim_not_found
          | :recovery_context_invalid
          | :response_contract_mismatch
          | :lock_timeout
          | :disconnected
          | :dispatched_unknown
          | :worker_timeout
          | :corrupt_payload
          | :store_failure
          | :store_invariant
          | :maintenance_overdue
          | :maintenance_undeclared
          | :maintenance_unverified
          | :maintenance_timeout
          | :lock_unavailable
          | :maintenance_not_installed
          | :maintenance_not_permitted
          | :maintenance_blinded
          | :untrusted_dependency
          | :prune_blocked

  @type t :: %__MODULE__{
          status: status(),
          claim: Claim.t() | nil,
          payload: binary() | nil,
          reason: reason() | nil,
          error: AshOnetime.Error.t() | nil,
          admission_dispatch: :not_started | :sent | :unknown,
          transaction: :open | :committed | :rolled_back | :unknown | :not_applicable
        }

  @spec success(status(), keyword()) :: t()
  def success(status, fields \\ [])
      when status in [:admitted, :collision, :processing, :complete, :complete_expired] do
    struct!(
      __MODULE__,
      [status: status, admission_dispatch: :sent, transaction: :open] ++ fields
    )
  end

  @spec committed(t()) :: t()
  def committed(%__MODULE__{status: status, transaction: :open} = result)
      when status in [:admitted, :processing, :complete, :complete_expired, :collision],
      do: %{result | transaction: :committed}

  @spec failure(
          reason(),
          :not_started | :sent | :unknown,
          :open | :committed | :rolled_back | :unknown | :not_applicable
        ) ::
          t()
  def failure(reason, dispatch, transaction) do
    %__MODULE__{
      status: :failure,
      reason: reason,
      error:
        if(reason == :maintenance_timeout,
          do: AshOnetime.Error.new(:maintenance_timeout, "maintenance statement timed out")
        ),
      admission_dispatch: dispatch,
      transaction: transaction
    }
  end
end
