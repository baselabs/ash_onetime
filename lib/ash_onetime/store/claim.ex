# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store.Claim do
  @moduledoc false

  alias AshOnetime.Verified

  @hash_bytes 32
  @max_verifier_id_bytes 128
  @max_retention_seconds 2_147_483_647
  @max_verified_components 16

  defmodule Request do
    @moduledoc false

    @enforce_keys [:strategy, :id, :operation_hash, :scope_hash, :key_hash]
    defstruct [
      :strategy,
      :id,
      :operation_hash,
      :scope_hash,
      :key_hash,
      :fingerprint,
      :retention_seconds,
      :response_retention_seconds,
      :recovery_binding,
      :verified,
      :max_age,
      :retain_for,
      :clock_skew,
      effect_local: true,
      clock: AshOnetime.Clock
    ]

    @type t :: %__MODULE__{
            strategy: :idempotency | :one_time_nonce,
            id: Ecto.UUID.t(),
            operation_hash: binary(),
            scope_hash: binary(),
            key_hash: binary(),
            fingerprint: binary() | nil,
            retention_seconds: pos_integer() | nil,
            response_retention_seconds: pos_integer() | nil,
            effect_local: boolean(),
            recovery_binding: AshOnetime.Recovery.Binding.t() | :invalid | nil,
            verified: [Verified.t()] | nil,
            max_age: non_neg_integer() | nil,
            retain_for: non_neg_integer() | nil,
            clock_skew: non_neg_integer() | nil,
            clock: module() | nil
          }
  end

  @enforce_keys [
    :strategy,
    :id,
    :logical_partition,
    :operation_hash,
    :scope_hash,
    :key_hash,
    :admitted_at,
    :retain_until,
    :inserted_at
  ]
  defstruct [
    :strategy,
    :id,
    :logical_partition,
    :operation_hash,
    :scope_hash,
    :key_hash,
    :fingerprint,
    :state,
    :response_partition,
    :response_codec,
    :response_digest,
    :hold_reference,
    :effect_local,
    :effect_attempt,
    :effect_state,
    :recovery_binding,
    :response_retain_until,
    :response_expired_at,
    :response_payload,
    :retention_seconds,
    :response_retention_seconds,
    :issued_at,
    :expires_at,
    :verifier_id,
    :admitted_at,
    :retain_until,
    :inserted_at
  ]

  @type t :: %__MODULE__{
          strategy: :idempotency | :one_time_nonce,
          id: Ecto.UUID.t(),
          logical_partition: binary(),
          operation_hash: binary(),
          scope_hash: binary(),
          key_hash: binary(),
          fingerprint: binary() | nil,
          state: :processing | :complete | nil,
          response_partition: Date.t() | nil,
          response_codec: binary() | nil,
          response_digest: binary() | nil,
          hold_reference: binary() | nil,
          effect_local: boolean() | nil,
          effect_attempt: non_neg_integer() | nil,
          effect_state:
            :local
            | :unknown
            | :unresolved
            | :held
            | :absent_proven
            | :finalized
            | :resolved
            | nil,
          recovery_binding: AshOnetime.Recovery.Binding.t() | nil,
          response_retain_until: DateTime.t() | nil,
          response_expired_at: DateTime.t() | nil,
          response_payload: binary() | nil,
          retention_seconds: pos_integer() | nil,
          response_retention_seconds: pos_integer() | nil,
          issued_at: DateTime.t() | nil,
          expires_at: DateTime.t() | nil,
          verifier_id: binary() | nil,
          admitted_at: DateTime.t(),
          retain_until: DateTime.t(),
          inserted_at: DateTime.t()
        }

  @spec idempotency(keyword()) :: {:ok, Request.t()} | {:error, :invalid_request}
  def idempotency(attributes) when is_list(attributes) do
    with {:ok, common} <- common(attributes),
         fingerprint when is_binary(fingerprint) and byte_size(fingerprint) == @hash_bytes <-
           Keyword.get(attributes, :fingerprint),
         retention_seconds
         when is_integer(retention_seconds) and retention_seconds > 0 and
                retention_seconds <= @max_retention_seconds <-
           Keyword.get(attributes, :retention_seconds),
         response_retention_seconds =
           Keyword.get(attributes, :response_retention_seconds, retention_seconds),
         true <-
           is_integer(response_retention_seconds) and response_retention_seconds > 0 and
             response_retention_seconds <= retention_seconds do
      {:ok,
       struct!(
         Request,
         common ++
           [
             strategy: :idempotency,
             fingerprint: fingerprint,
             retention_seconds: retention_seconds,
             response_retention_seconds: response_retention_seconds
           ]
       )}
    else
      _other -> {:error, :invalid_request}
    end
  end

  def idempotency(_attributes), do: {:error, :invalid_request}

  @spec nonce(keyword()) :: {:ok, Request.t()} | {:error, :invalid_request}
  def nonce(attributes) when is_list(attributes) do
    with {:ok, common} <- common(attributes),
         verified
         when is_list(verified) and verified != [] and
                length(verified) <= @max_verified_components <-
           Keyword.get(attributes, :verified),
         true <- Enum.all?(verified, &valid_verified?/1),
         max_age when is_integer(max_age) and max_age >= 0 <- Keyword.get(attributes, :max_age),
         clock_skew when is_integer(clock_skew) and clock_skew >= 0 <-
           Keyword.get(attributes, :clock_skew),
         true <- valid_retention?(attributes, max_age, clock_skew),
         clock when is_atom(clock) <- Keyword.get(attributes, :clock, AshOnetime.Clock) do
      {:ok,
       struct!(
         Request,
         common ++
           [
             strategy: :one_time_nonce,
             verified: verified,
             max_age: max_age,
             retain_for: Keyword.get(attributes, :retain_for),
             clock_skew: clock_skew,
             clock: clock
           ]
       )}
    else
      _other -> {:error, :invalid_request}
    end
  end

  def nonce(_attributes), do: {:error, :invalid_request}

  defp valid_retention?(attributes, max_age, clock_skew) do
    not Keyword.has_key?(attributes, :retain_for) or
      AshOnetime.Window.valid_retention?(
        max_age,
        Keyword.get(attributes, :retain_for),
        clock_skew
      )
  end

  defp common(attributes) do
    values =
      for name <- [:operation_hash, :scope_hash, :key_hash] do
        {name, Keyword.get(attributes, name)}
      end

    if Enum.all?(values, fn {_name, value} ->
         is_binary(value) and byte_size(value) == @hash_bytes
       end) do
      {:ok, [id: Ecto.UUID.generate()] ++ values}
    else
      {:error, :invalid_request}
    end
  end

  defp valid_verifier_id?(value) do
    is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @max_verifier_id_bytes
  end

  defp valid_verified?(%Verified{verifier_id: verifier_id}), do: valid_verifier_id?(verifier_id)
  defp valid_verified?(_verified), do: false
end
