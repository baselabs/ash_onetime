# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store do
  @moduledoc false

  alias AshOnetime.Store.{Claim, Postgres, Result}

  @callback claim(term(), Claim.Request.t()) :: Result.t()
  @callback claim_committed(term(), Claim.Request.t(), keyword()) :: Result.t()
  @callback record_outcome_committed(term(), Claim.t(), :held | :absent_proven, keyword()) ::
              Result.t()
  @callback lock_for_effect(term(), Claim.t(), keyword()) :: Result.t()
  @callback complete(term(), Claim.t(), binary(), binary(), binary()) :: Result.t()
  @callback complete_external(term(), Claim.t(), binary(), binary(), binary()) :: Result.t()
  @callback complete(term(), Claim.t(), binary(), binary(), binary(), binary() | nil) ::
              Result.t()
  @callback complete_external(term(), Claim.t(), binary(), binary(), binary(), binary() | nil) ::
              Result.t()
  @callback complete_external(
              term(),
              Claim.t(),
              binary(),
              binary(),
              binary(),
              binary() | nil,
              keyword()
            ) ::
              Result.t()
  @callback load(term(), Claim.t(), keyword()) :: Result.t()

  @doc false
  @spec claim(term(), Claim.Request.t()) :: Result.t()
  def claim(target, request), do: Postgres.claim(target, request)

  @doc false
  @spec claim_committed(term(), Claim.Request.t()) :: Result.t()
  def claim_committed(target, request), do: Postgres.claim_committed(target, request, [])

  @doc false
  @spec claim_committed(term(), Claim.Request.t(), keyword()) :: Result.t()
  def claim_committed(target, request, options),
    do: Postgres.claim_committed(target, request, options)

  @doc false
  def record_outcome_committed(target, claim, outcome, options),
    do: Postgres.record_outcome_committed(target, claim, outcome, options)

  @doc false
  @spec lock_for_effect(term(), Claim.t(), keyword()) :: Result.t()
  def lock_for_effect(target, claim, options),
    do: Postgres.lock_for_effect(target, claim, options)

  @doc false
  @spec complete(term(), Claim.t(), binary(), binary(), binary()) :: Result.t()
  def complete(target, claim, codec, digest, encoded_response) do
    Postgres.complete(target, claim, codec, digest, encoded_response)
  end

  @doc false
  @spec complete_external(term(), Claim.t(), binary(), binary(), binary()) :: Result.t()
  def complete_external(target, claim, codec, digest, encoded_response) do
    Postgres.complete_external(target, claim, codec, digest, encoded_response)
  end

  @doc false
  @spec complete(term(), Claim.t(), binary(), binary(), binary(), binary() | nil) :: Result.t()
  def complete(target, claim, codec, digest, payload, reference),
    do: Postgres.complete(target, claim, codec, digest, payload, reference)

  @doc false
  @spec complete_external(term(), Claim.t(), binary(), binary(), binary(), binary() | nil) ::
          Result.t()
  def complete_external(target, claim, codec, digest, payload, reference),
    do: Postgres.complete_external(target, claim, codec, digest, payload, reference)

  @doc false
  @spec complete_external(
          term(),
          Claim.t(),
          binary(),
          binary(),
          binary(),
          binary() | nil,
          keyword()
        ) :: Result.t()
  def complete_external(target, claim, codec, digest, payload, reference, options),
    do: Postgres.complete_external(target, claim, codec, digest, payload, reference, options)

  @doc false
  @spec load(term(), Claim.t(), keyword()) :: Result.t()
  def load(target, claim, options), do: Postgres.load(target, claim, options)

  @doc false
  @spec committed_completion(term(), Claim.t()) :: :complete | :absent | Result.t()
  def committed_completion(target, claim), do: Postgres.committed_completion(target, claim)

  @type cleanup_counts :: %{
          responses_expired: non_neg_integer(),
          idempotency: non_neg_integer(),
          nonce: non_neg_integer(),
          payload_partitions: non_neg_integer(),
          payload_partitions_kept: non_neg_integer(),
          payload_partitions_refused: %{optional(atom()) => non_neg_integer()}
        }

  @doc false
  @spec cleanup(term(), pos_integer()) :: {:ok, cleanup_counts()} | Result.t()
  def cleanup(target, batch_size), do: cleanup(target, batch_size, 8)

  @doc false
  @spec cleanup(term(), pos_integer(), non_neg_integer()) ::
          {:ok, cleanup_counts()} | Result.t()
  def cleanup(target, batch_size, partition_limit) do
    case Postgres.cleanup(target, batch_size, partition_limit) do
      {:ok, counts} = success ->
        emit_cleanup(target, counts)
        success

      %Result{} = result ->
        result
    end
  end

  @type held_backlog :: %{
          held_count: non_neg_integer(),
          oldest_age_seconds: non_neg_integer() | nil
        }

  @doc """
  Counts held idempotency claims and reports the oldest admission's age in seconds.

  An unreleased hold is kept forever by design. `oldest_age_seconds` is nil for an empty
  backlog. Counts include only rows visible to the connecting role under row security;
  they are not necessarily installation totals. Returns `{:ok, backlog}` or a store failure.
  """
  @spec held_backlog(term(), keyword()) :: {:ok, held_backlog()} | Result.t()
  def held_backlog(target, options \\ []), do: Postgres.held_backlog(target, options)

  @type processing_backlog :: %{
          processing_count: non_neg_integer(),
          oldest_age_seconds: non_neg_integer() | nil
        }

  @doc """
  Observes the abandoned-`processing` backlog: how many idempotency recovery points are in
  `processing` state and the age, in seconds, of the oldest.

  A pull-based surface for operators to watch abandonment accumulate before it becomes a storage
  denial of service and to size the reaper's abandonment horizon. `oldest_age_seconds` is `nil`
  when there are no processing claims. Returns `{:ok, backlog}` or an `AshOnetime.Store.Result`
  failure.
  """
  @spec processing_backlog(term(), keyword()) :: {:ok, processing_backlog()} | Result.t()
  def processing_backlog(target, options \\ []), do: Postgres.processing_backlog(target, options)

  @doc """
  Deletes abandoned `processing` idempotency recovery points past an abandonment horizon.

  Opt-in and bounded. A `processing` claim is reaped only when it is older than
  `abandonment_seconds` AND older than the migration's hard safety floor AND past its own
  retention horizon — the delete guard re-enforces all three, so a still-recoverable in-flight
  claim is never removed. `abandonment_seconds` must be at least the migration floor (86_400 s);
  a smaller horizon is rejected by the database.

  Returns `{:ok, reaped_count}` or an `AshOnetime.Store.Result` failure.
  """
  @spec reap(term(), pos_integer(), pos_integer()) :: {:ok, non_neg_integer()} | Result.t()
  def reap(target, batch_size, abandonment_seconds) do
    case Postgres.reap(target, batch_size, abandonment_seconds) do
      {:ok, count} = success ->
        emit_reap(target, count)
        success

      %Result{} = result ->
        result
    end
  end

  @doc """
  Creates the next `months_ahead` monthly `response_payloads` range partitions so payloads
  past the install window land in droppable monthly partitions. Idempotent and
  concurrency-safe (advisory-locked). The maintenance pass schedules this step.
  When coverage lapses, payloads route to `_default`, which claim
  cleanup still empties row by row but which is never reclaimed as a whole table.

  Returns `{:ok, %{partitions_created: n}}` or an `AshOnetime.Store.Result` failure.
  """
  @spec roll_partitions(term(), pos_integer()) ::
          {:ok, %{partitions_created: non_neg_integer()}} | Result.t()
  def roll_partitions(target, months_ahead) do
    case Postgres.roll_partitions(target, months_ahead) do
      {:ok, %{partitions_created: count}} = success ->
        # Only emit when partitions were actually created — an idle scheduled roll (count: 0)
        # is a no-op and should not fire a :partitions_created event that misleads dashboards.
        if count > 0, do: emit_roll(target, count)
        success

      %Result{} = result ->
        result
    end
  end

  defp emit_cleanup(%Postgres.Target{repo_module: repo}, counts) do
    _ =
      AshOnetime.Telemetry.cleanup(
        :idempotency,
        repo,
        :cleanup,
        counts.responses_expired,
        :responses_expired
      )

    _ =
      AshOnetime.Telemetry.cleanup(
        :idempotency,
        repo,
        :cleanup,
        counts.idempotency,
        :claims_deleted
      )

    _ =
      AshOnetime.Telemetry.cleanup(:one_time_nonce, repo, :cleanup, counts.nonce, :claims_deleted)

    _ =
      AshOnetime.Telemetry.cleanup(
        :idempotency,
        repo,
        :cleanup,
        counts.payload_partitions,
        :partitions_dropped
      )

    # Only emit when something was kept by refusal — a normal occupied
    # partition is kept every run and would bury the signal.
    refused = counts.payload_partitions_refused |> Map.values() |> Enum.sum()

    # rule:rls-prune-refusal-telemetry
    if refused > 0 do
      AshOnetime.Telemetry.cleanup(
        :idempotency,
        repo,
        :cleanup,
        refused,
        :partitions_kept
      )
    end

    :ok
  end

  defp emit_reap(%Postgres.Target{repo_module: repo}, count) do
    _ = AshOnetime.Telemetry.reap(:idempotency, repo, :reap, count, :claims_reaped)
    :ok
  end

  defp emit_roll(%Postgres.Target{repo_module: repo}, count) do
    _ =
      AshOnetime.Telemetry.cleanup(:idempotency, repo, :cleanup, count, :partitions_created)

    :ok
  end
end
