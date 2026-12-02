# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Cache.Ets do
  @moduledoc """
  Bounded, TTL-aware ETS cache for completed responses.

  See [Response configuration](../../../documentation/topics/strategies/idempotency.md#response-configuration).

  Entries carry monotonic expiry deadlines. `get/1` rejects and lazily deletes expired
  entries; `put/3` evicts the oldest deadline when the entry cap is reached.
  PostgreSQL remains authoritative: `AshOnetime.Cache` validates every returned entry.

  Reads go straight to the table. Writes go through the owning process, so the cap check,
  the eviction and the insert are one step and concurrent writers never exceed the cap.

  ## Supervision

  The GenServer owns the table. Add it to your supervision tree:

      children = [
        {AshOnetime.Cache.Ets, max_entries: 10_000}
      ]

  Configure the cache module:

      config :ash_onetime, cache: AshOnetime.Cache.Ets

  The table is named `AshOnetime.Cache.Ets`: this adapter supports one instance per VM.
  Losing the process destroys the table; a miss falls through to PostgreSQL.

  ## Options

    * `:max_entries` — entry-count cap, default 10_000. The per-entry byte ceiling
      comes from `AshOnetime.Cache` (`max_entry_bytes`).

  Eviction scans for the oldest deadline; expiry is lazy, with no background sweeper.
  Size the cache for the workload or supply another adapter.
  """

  @behaviour AshOnetime.Cache
  @behaviour GenServer

  alias AshOnetime.Cache.Entry

  @table __MODULE__
  @default_max_entries 10_000
  @options Spark.Options.new!(max_entries: [type: :pos_integer, default: @default_max_entries])

  # The table stores entries as `{key, %Entry{}, expiry_monotonic}` plus a `{:__config__, n}`
  # row carrying the max-entries cap. The owning GenServer is the table owner and its only
  # writer of new entries. `:public` lets admission processes read without a message round
  # trip, and delete their own expired or invalidated keys, which can only lower the count.
  @table_options [:set, :public, :named_table, {:read_concurrency, true}]

  ## Public API

  @doc """
  A supervisor child specification for the owning GenServer.

  ## Options

    * `:max_entries` — the bounded entry cap (default 10_000).

  Add it to your supervision tree:

      children = [
        {AshOnetime.Cache.Ets, max_entries: 10_000}
      ]
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @doc """
  Starts the owning GenServer for the ETS table.

  ## Options

    * `:max_entries` — the bounded entry cap (default 10_000).

  Returns `{:ok, pid}`, `{:error, {:already_started, pid}}`, or a Spark option error.
  """
  @spec start_link(keyword()) ::
          GenServer.on_start() | {:error, Spark.Options.ValidationError.t()}
  def start_link(opts \\ []) do
    with {:ok, options} <- Spark.Options.validate(opts, @options) do
      GenServer.start_link(__MODULE__, options[:max_entries], name: @table)
    end
  end

  @doc """
  Returns the configured max-entries cap.
  """
  @spec max_entries() :: pos_integer()
  def max_entries do
    case :ets.lookup(@table, :__config__) do
      [{:__config__, max_entries}] -> max_entries
      [] -> @default_max_entries
    end
  end

  @doc """
  Drops every entry from the cache (the table and config are retained).

  Safe to call while the cache is serving; `get/1` calls during a wipe may race with the
  delete and return `:miss`, which is always safe (a miss falls through to PostgreSQL).
  """
  @spec clear() :: :ok
  def clear do
    try do
      :ets.foldl(
        fn
          {:__config__, _}, acc -> acc
          {key, _entry, _expiry}, _acc -> :ets.delete(@table, key)
        end,
        :ok,
        @table
      )
    catch
      :error, :badarg -> :ok
    end

    :ok
  end

  ## AshOnetime.Cache callbacks

  @impl AshOnetime.Cache
  def get(key) when is_binary(key) do
    case :ets.lookup(@table, key) do
      [{^key, %Entry{} = entry, expiry}] ->
        if expiry > System.monotonic_time(:second) do
          {:ok, entry}
        else
          # Lazy expiry: delete exactly the expired row, never a fresh one written since.
          :ets.delete_object(@table, {key, entry, expiry})
          :miss
        end

      [] ->
        :miss
    end
  catch
    :error, :badarg -> {:error, :unavailable}
  end

  @impl AshOnetime.Cache
  def put(key, %Entry{} = entry, ttl_seconds)
      when is_binary(key) and is_integer(ttl_seconds) and ttl_seconds > 0 do
    # rule:ets-cap-serialized-put
    GenServer.call(@table, {:put, key, entry, ttl_seconds})
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def put(_key, _entry, _ttl_seconds), do: {:error, :invalid_entry}

  @impl AshOnetime.Cache
  def delete(key) when is_binary(key) do
    :ets.delete(@table, key)
    :ok
  catch
    :error, :badarg -> :ok
  end

  ## GenServer callbacks

  @impl GenServer
  def init(max_entries) do
    :ets.new(@table, @table_options)
    :ets.insert(@table, {:__config__, max_entries})
    {:ok, %{max_entries: max_entries}}
  end

  @impl GenServer
  def handle_call({:put, key, entry, ttl_seconds}, _from, state) do
    unless :ets.member(@table, key), do: maybe_evict(state.max_entries)
    :ets.insert(@table, {key, entry, System.monotonic_time(:second) + ttl_seconds})
    {:reply, :ok, state}
  end

  def handle_call(_msg, _from, state), do: {:reply, {:error, :unknown_call}, state}

  @impl GenServer
  def handle_cast(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, _state) do
    # The table is owned by this process and destroyed automatically on terminate. Nothing to
    # do; the clause documents the ownership invariant explicitly.
    :ok
  end

  ## Eviction

  defp maybe_evict(cap) do
    # Subtract 1 for the :__config__ row that is not a cache entry.
    if :ets.info(@table, :size) - 1 >= cap, do: evict_oldest(), else: :ok
  end

  defp evict_oldest do
    # A single oldest-by-deadline entry. Under sustained churn this is O(n) per evicting put,
    # which is the documented trade-off of the reference adapter (a high-throughput deployment
    # should reach for a dedicated cache). The fold is bounded by the cap.
    oldest =
      :ets.foldl(
        fn
          {:__config__, _}, acc ->
            acc

          {key, _entry, expiry}, nil ->
            {key, expiry}

          {key, _entry, expiry}, {_acc_key, acc_expiry} when expiry < acc_expiry ->
            {key, expiry}

          _row, acc ->
            acc
        end,
        nil,
        @table
      )

    case oldest do
      {key, _expiry} -> :ets.delete(@table, key)
      nil -> :ok
    end
  end
end
