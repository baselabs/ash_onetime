# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.QueryOrigins do
  @moduledoc false
  alias AshOnetime.Test.ExitBoundary.References

  def observed_keys(events, table) do
    for %{event: {_, :call, {:ets, :lookup, [^table, key]}}} <- events,
        into: MapSet.new(),
        do: key
  end

  def build(indexed, side) do
    history = side.connection_history
    historical = history.indexed.query_cache
    keys = indexed.query_cache.keys

    ids =
      for {key, status, _, {id, query}} <- historical.rows,
          status in [:cache, :cached],
          MapSet.member?(keys, key),
          into: %{},
          do: {statement(query), id}

    # The committed baseline can retain a successful insertion from the raw
    # prefix. Its own primitive generator remains authoritative after a cut;
    # the suffix's cross-side O1 inventory cannot recreate that occurrence.
    generated =
      for {_index, pair} <- history.native.pairs,
          %{pid: pid, mfa: {:erlang, :unique_integer, arity}} <- [pair.source],
          arity in [0, 1],
          {^pid, :return_from, {:erlang, :unique_integer, ^arity}, value} <-
            [pair.returned.event],
          is_integer(value),
          do: {pid, pair.returned.index, value}

    before = Map.get(side.historical, :event_offset, 0)

    cache_events =
      for {_index,
           %{
             source: %{event: {_, :call, {:ets, _, [table | _]}}} = source,
             returned: returned
           }} <- history.native.pairs,
          table == historical.table,
          index <- [source.index, returned.index],
          index >= before,
          into: MapSet.new(),
          do: index

    result =
      Enum.reduce(history.states.table_commits, %{ids: ids, errors: []}, fn commit, state ->
        promote_commit(commit, state, historical.table, history.native.pairs, {keys, generated})
      end)

    names =
      Map.new(result.ids, fn {sql, id} ->
        {sql, References.query_name(id, side.historical.repo_metadata)}
      end)

    result |> Map.put(:names, names) |> Map.put(:cache_events, cache_events)
  end

  defp promote_commit(%{table: table, origin: origin}, state, table, pairs, {keys, generated})
       when is_integer(origin) do
    source = Map.fetch!(pairs, origin).source

    case source.event do
      {_, :call, {:ets, :insert_new, [_, {key, :cache, _, {id, query}}]}} ->
        if MapSet.member?(keys, key),
          do: promote(state, source, id, query, generated),
          else: state

      _ ->
        state
    end
  end

  defp promote_commit(_commit, state, _table, _pairs, _generated), do: state

  defp promote(state, source, id, query, generated) do
    own_origin? =
      Enum.any?(generated, fn {pid, index, value} ->
        pid == source.pid and index < source.index and value == id
      end)

    if own_origin?,
      do: %{state | ids: Map.put(state.ids, statement(query), id)},
      else: %{state | errors: [{source, id, :missing_unique_integer_origin} | state.errors]}
  end

  def expected_name(origins, query), do: Map.fetch(origins.names, statement(query))
  defp statement(%Postgrex.Query{statement: sql}), do: IO.iodata_to_binary(sql)
  defp statement(sql), do: IO.iodata_to_binary(sql)
end
