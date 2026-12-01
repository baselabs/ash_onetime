# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Oban.Worker) do
  defmodule AshOnetime.Oban.PartitionWorker do
    @moduledoc """
    Schedules and repairs monthly response partitions through Oban.

    See [Forward response partitions](../../../documentation/topics/operations/operations.md#forward-response-partitions).

    Optional Oban entry point for forward response-partition creation, mirroring
    `mix ash_onetime.roll_partitions`. Schedule it ahead of the retention horizon (e.g. daily or
    weekly) so payloads never route to the `_default` partition; without it, payloads past the
    install window land in `_default`, which claim cleanup empties at retention but which is
    never reclaimed as a table.

    Runs on a dedicated `:ash_onetime_partitions` queue (separate from `CleanupWorker`'s
    `:ash_onetime_cleanup`) so forward partition creation does not compete with cleanup for
    queue slots under saturation. Configure the queue in
    your Oban config (`queues: [ash_onetime_partitions: N]`) or jobs sit unscheduled.
    """

    use Oban.Worker, queue: :ash_onetime_partitions, max_attempts: 3

    alias AshOnetime.Store
    alias AshOnetime.Store.Postgres
    alias AshOnetime.Store.Result

    # Bounded jittered backoff — see CleanupWorker for the rationale. A discarded job leaves a
    # month of payloads in `_default`, deleted at retention by claim cleanup but never
    # reclaimable as a table (operations.md). A failed roll returns fast under its own 5s lock_timeout, and the
    # [30,60)s / [60,90)s spacing gives a still-holding contender time to finish instead of
    # re-colliding with it at the default's ~17-21s.
    @base_backoff_seconds 30
    @max_backoff_seconds 120

    @impl Oban.Worker
    def backoff(%Oban.Job{attempt: attempt}) do
      delay = @base_backoff_seconds * attempt + :rand.uniform(@base_backoff_seconds) - 1
      min(delay, @max_backoff_seconds)
    end

    @impl Oban.Worker
    def perform(%Oban.Job{args: arguments}) when is_map(arguments) do
      with {:ok, repo} <- repo(arguments["repo"]),
           {:ok, prefix} <- prefix(arguments["prefix"]),
           {:ok, months} <- bounded(arguments["months"], 3, 1, 24),
           {:ok, _result} <-
             Store.roll_partitions(Postgres.for_repo(repo, prefix), months) do
        :ok
      else
        {:error, :invalid_arguments} ->
          {:discard, :invalid_arguments}

        # Store.roll_partitions returns a bare %Result{} on failure (not {:error, %Result{}}),
        # so it falls through here. Embed the Result.reason so Oban's job error carries the
        # distinguishable cause (:lock_unavailable / :disconnected / :store_invariant / ...) past
        # exhaustion, not an opaque :roll_partitions_failed.
        %Result{reason: reason} ->
          {:error, {:roll_partitions_failed, reason}}
      end
    end

    def perform(_job), do: {:discard, :invalid_arguments}

    defp repo(name) when is_binary(name) do
      module = Module.safe_concat(String.split(name, ".", trim: true))

      if Code.ensure_loaded?(module) and function_exported?(module, :config, 0),
        do: {:ok, module},
        else: {:error, :invalid_arguments}
    rescue
      ArgumentError -> {:error, :invalid_arguments}
    end

    defp repo(_name), do: {:error, :invalid_arguments}

    defp prefix(nil), do: {:ok, nil}
    defp prefix(value) when is_binary(value) and byte_size(value) in 1..63, do: {:ok, value}
    defp prefix(_value), do: {:error, :invalid_arguments}

    defp bounded(nil, default, _minimum, _maximum), do: {:ok, default}

    defp bounded(value, _default, minimum, maximum)
         when is_integer(value) and value >= minimum and value <= maximum,
         do: {:ok, value}

    defp bounded(_value, _default, _minimum, _maximum), do: {:error, :invalid_arguments}
  end
end
