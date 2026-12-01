# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Error do
  @moduledoc """
  Typed failure returned by AshOnetime boundary modules.

  See [Error codes and HTTP status](../../documentation/reference/errors.md).

  A [Splode](https://hexdocs.pm/splode) leaf whose Ash class follows the failure's
  meaning. Use `code/1` to recover the stable package code from the leaf or an Ash
  error wrapper.

  `:replay_relationship_change` refuses relationship changes that reach completion on a
  replay. Its fixed message is "relationship changes cannot run on a replay", its details
  are empty, and the action's transaction is explicitly rolled back.
  """

  # rule:error-splode-membership
  use Splode.Error, class: :invalid, fields: [:code, :message, :details]

  @forbidden ~w(
    algorithm_mismatch claim_not_found invalid_nonce_window invalid_signature key_not_found
    key_unusable namespace_mismatch outside_window response_rejected response_rollback
    verification_failed
  )a
  @framework ~w(
    admission_request_invalid clock_fault corrupt_payload custody_contract_violation
    executing_only_invalid executing_only_lost in_transaction install_mismatch
    invalid_evaluated_at maintenance_blinded maintenance_not_permitted missing_prefix
    not_in_transaction prune_blocked recovery_context_invalid replay_relationship_change
    response_classifier_failed response_classifier_invalid response_codec_failed
    response_codec_invalid response_codec_mismatch response_completion_failed
    response_contract_invalid response_contract_mismatch response_digest_mismatch
    response_fields_invalid response_payload_invalid response_persisted_state_invalid
    response_value_invalid signing_failed store_invariant telemetry_invalid
    unsupported_isolation untrusted_dependency verifier_contract_violation
  )a
  @unknown ~w(
    admission_unavailable boundary_unavailable checkout_unavailable custody_timeout
    custody_unavailable disconnected dispatched_unknown external_effect_unavailable
    external_recovery_unavailable lock_timeout lock_unavailable maintenance_overdue
    maintenance_timeout maintenance_undeclared maintenance_unverified outcome_unknown
    outcome_unrecorded rolled_back store_failure verification_timeout worker_timeout
  )a

  @type t :: %__MODULE__{
          code: atom(),
          message: String.t(),
          details: map(),
          class: :invalid | :forbidden | :framework | :unknown
        }

  @impl true
  def exception(opts) do
    opts
    |> Keyword.put_new(:details, %{})
    |> Keyword.put(:class, class(opts[:code]))
    |> super()
  end

  @spec new(atom(), String.t(), map()) :: t()
  def new(code, message, details \\ %{})
      when is_atom(code) and is_binary(message) and is_map(details) do
    %__MODULE__{code: code, message: message, details: details, class: class(code)}
  end

  defp class(code) when code in @forbidden, do: :forbidden
  defp class(code) when code in @framework, do: :framework
  defp class(code) when code in @unknown, do: :unknown
  defp class(_code), do: :invalid

  @doc """
  Returns the typed `:code` from an `AshOnetime.Error` or the first package leaf
  inside an Ash error class wrapper.

  Returns `nil` for any other value (including exceptions that are not `AshOnetime.Error`
  and class wrappers carrying no `AshOnetime.Error` leaf), so a caller can distinguish
  "ash_onetime rejected this with a known code" from "some other error occurred" without
  pattern-matching the wrapper shape.
  """
  @spec code(t() | Exception.t() | term()) :: atom() | nil
  def code(%__MODULE__{code: code}), do: code

  def code(%{errors: errors}) when is_list(errors) do
    case Enum.find(errors, &match?(%__MODULE__{}, &1)) do
      %__MODULE__{code: code} -> code
      nil -> nil
    end
  end

  def code(_other), do: nil

  @impl true
  def message(%__MODULE__{message: message}) do
    message
  end
end
