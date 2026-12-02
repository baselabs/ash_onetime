# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.Historical do
  alias AshOnetime.Test.ExitBoundary.ConnectionDecoders
  alias AshOnetime.Test.ExitBoundary.ConnectionHistory
  alias AshOnetime.Test.ExitBoundary.ConnectionProtocol
  alias AshOnetime.Test.ExitBoundary.ConnectionStates
  alias AshOnetime.Test.ExitBoundary.ConnectionTls
  alias AshOnetime.Test.ExitBoundary.NativeTransport
  alias AshOnetime.Test.Repo
  alias Ecto.Adapters.SQL
  import Postgrex.Messages, only: [row_field: 1]
  @moduledoc false

  def capture(prefix) do
    %{rows: relations} =
      SQL.query!(
        Repo.get_dynamic_repo(),
        "SELECT c.oid::bigint, c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1",
        [prefix]
      )

    %{rows: payload_children} =
      SQL.query!(
        Repo.get_dynamic_repo(),
        "SELECT child.relname FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class child ON child.oid = i.inhrelid JOIN pg_catalog.pg_class parent ON parent.oid = i.inhparent JOIN pg_catalog.pg_namespace n ON n.oid = parent.relnamespace WHERE n.nspname = $1 AND parent.relname = $2",
        [prefix, AshOnetime.Test.ExitBoundary.Registry.database_statements().payload.table]
      )

    %{pid: pool} = Ecto.Repo.Registry.lookup(Repo.get_dynamic_repo())
    DBConnection.get_connection_metrics(pool)

    tables =
      for table <- :ets.all(),
          :ets.info(table, :name) in [DBConnection.Holder, DBConnection.ConnectionPool.Queue],
          do: {table, readable(table)}

    connections =
      for {table, rows} <- tables,
          {:conn, owner, Postgrex.Protocol, %Postgrex.Protocol{} = protocol, lock, clock,
           deadline, status} <- rows,
          into: %{},
          do:
            {table,
             Map.merge(transport(protocol), %{
               owner: owner,
               pool: :ets.info(table, :heir),
               history_owner_traced?: ConnectionHistory.traced?(owner),
               protocol: protocol,
               lock: lock,
               clock: clock,
               deadline: deadline,
               status: status
             })}

    owners =
      connections
      |> Enum.map(fn {_holder, connection} -> connection.owner end)
      |> Enum.uniq()
      |> Map.new(&{&1, :sys.get_state(&1)})

    connections =
      Map.new(connections, fn {holder, connection} ->
        {holder, Map.put(connection, :owner_machine, Map.fetch!(owners, connection.owner))}
      end)

    owner_machines = captured_owners(connections)

    cache_expiries =
      if :ets.whereis(AshOnetime.Cache.Ets) == :undefined,
        do: %{},
        else:
          Map.new(
            for {key, %AshOnetime.Cache.Entry{}, expiry} <- :ets.tab2list(AshOnetime.Cache.Ets),
                do: {key, expiry}
          )

    metadata = Ecto.Repo.Registry.lookup(Repo.get_dynamic_repo())
    query_cache = %{table: metadata.cache, rows: readable(metadata.cache)}
    origins = ConnectionHistory.snapshot()
    preparations = ConnectionHistory.snapshot(:preparations)
    connections = Map.new(connections, fn {holder, c} -> {holder, descriptors(c, origins)} end)

    catalogs =
      for {_, %{port: port, descriptors: descriptors}} <- connections,
          into: %{} do
        statements =
          Map.new(descriptors, fn origin ->
            {origin.query.name,
             %{
               sql: IO.iodata_to_binary(origin.query.statement),
               statement: {:historical_statement, origin.query.name},
               parameter_types: origin.parameters,
               columns: origin.columns || [],
               description: if(is_nil(origin.columns), do: :none, else: :rows),
               binds: []
             }}
          end)

        {port, statements}
      end

    %{
      prepared_catalogs: catalogs,
      connection_framing: %{},
      connection_decoders: ConnectionDecoders.initial_cursors(connections),
      connection_protocols:
        Map.new(catalogs, fn {port, statements} ->
          {port, ConnectionProtocol.new(statements)}
        end),
      query_origins: origins,
      query_preparations: preparations,
      query_cache: query_cache,
      payload_children: Enum.map(payload_children, &hd/1),
      cache_expiries: cache_expiries,
      repo: Repo.get_dynamic_repo(),
      repo_metadata: Ecto.Repo.Registry.lookup(Repo.get_dynamic_repo()),
      connections: connections,
      connection_owners: owner_machines,
      relations: Map.new(relations, fn [oid, name] -> {oid, name} end),
      pool_clocks:
        for(
          {_table, rows} <- tables,
          {{at, holder}} <- rows,
          Map.has_key?(connections, holder),
          do: {holder, at}
        )
        |> Map.new()
    }
  end

  defp captured_owners(connections) do
    for {holder, %{owner: owner, owner_machine: {name, data}}} <- connections,
        %{mod: Postgrex.Protocol, state: %Postgrex.Protocol{} = protocol} <- [data],
        into: %{} do
      version = %{holder: holder, protocol: protocol, origin: {:historical_owner, owner}}
      {owner, %{name: name, data: data, version: version}}
    end
  end

  # A cut is the state strictly before its captured event. Native writes may
  # linearize anywhere between call and return, so a crossing write refuses the
  # cut instead of borrowing either its earlier row or its eventual result.
  def cut(historical, proof, before) when is_integer(before) do
    tables = MapSet.new(proof.states.table_commits, & &1.table)
    holders = MapSet.new(proof.states.commits, & &1.holder)

    crossing =
      proof.native.pairs
      |> Map.values()
      |> Enum.filter(fn pair ->
        pair.source.index < before and before <= pair.returned.index and
          cut_write?(pair.source.event, tables, holders)
      end)
      |> Enum.min_by(& &1.source.index, fn -> nil end)

    errors =
      proof.native.errors ++ proof.reads.errors ++ proof.decoders.errors ++ proof.states.errors

    cond do
      errors != [] ->
        {:error, %{rule: :cut_unvalidated_connection, index: before}}

      crossing ->
        {:error, %{rule: :cut_inflight_native_write, index: crossing.source.index}}

      true ->
        committed_cut(historical, proof, before)
    end
  end

  defp cut_write?({_, :call, {:ets, function, [table | _]}}, tables, holders)
       when function in [
              :insert,
              :insert_new,
              :update_element,
              :delete,
              :delete_object,
              :delete_all_objects,
              :give_away
            ],
       do: MapSet.member?(tables, table) or MapSet.member?(holders, table)

  defp cut_write?(_event, _tables, _holders), do: false

  defp committed_cut(historical, proof, before) do
    rows = committed_before(proof.states.commits, :holder, before)
    tables = committed_before(proof.states.table_commits, :table, before)

    protocols =
      stream_cut(historical.connection_protocols, proof.reads.versions, before, :protocol)

    framing = stream_cut(historical.connection_framing, proof.reads.versions, before, :framing)

    decoders =
      stream_cut(historical.connection_decoders, proof.decoders.timeline, before, :cursor)

    catalogs = Map.new(protocols, fn {port, protocol} -> {port, protocol.statements} end)
    origins = descriptor_cut(historical.query_origins, proof, before)
    owners = committed_before(proof.states.owner_commits, :owner, before)

    connections =
      for {holder, commit} <- rows,
          {:conn, owner, Postgrex.Protocol, protocol, lock, clock, deadline, status} <- [
            commit.row
          ],
          into: %{} do
        previous = Map.fetch!(proof.states.holder_origins, holder)
        machine = Map.get(owners, owner)
        cache = cache_cut(protocol.queries, tables)

        descriptors = active_descriptors(origins, protocol, cache.rows, previous.port)

        connection =
          Map.merge(previous, %{
            owner: owner,
            protocol: protocol,
            lock: lock,
            clock: clock,
            deadline: deadline,
            status: status,
            query_cache: cache,
            descriptors: descriptors
          })

        connection =
          if machine && machine.machine do
            Map.put(connection, :owner_machine, {machine.machine.name, machine.machine.data})
          else
            connection
          end

        {holder, connection}
      end

    checkpoint = %{
      historical
      | connections: connections,
        query_cache: cache_cut(historical.query_cache.table, tables),
        prepared_catalogs: catalogs,
        connection_framing: framing,
        connection_decoders: decoders,
        connection_protocols: protocols,
        query_origins: origins,
        pool_clocks: pool_clock_cut(historical, connections, proof.native.pairs, before)
    }

    checkpoint =
      Map.put(
        checkpoint,
        :connection_owners,
        Map.new(for {owner, %{machine: machine}} <- owners, machine != nil, do: {owner, machine})
      )

    checkpoint =
      Map.put(
        checkpoint,
        :connection_holder_origins,
        Map.filter(proof.states.holder_origins, fn {_holder, origin} ->
          Map.get(origin, :holder_origin_index, -1) < before
        end)
      )

    checkpoint =
      checkpoint
      |> Map.put(:connection_native_roots, proof.native_roots)
      |> Map.put(
        :connection_program_events,
        Enum.take_while(proof.program_events, &(&1.index < before))
      )
      |> Map.put(
        :connection_decoder_program,
        ConnectionDecoders.checkpoint(proof.decoders, before)
      )
      |> Map.put(:connection_state_program, ConnectionStates.checkpoint(proof.states, before))

    {:ok, Map.put(checkpoint, :event_offset, before)}
  end

  defp active_descriptors(origins, protocol, rows, port) do
    for origin <- origins,
        origin.sock === protocol.sock and origin.query.types === protocol.types,
        origin.parameters === origin.query.param_oids,
        Enum.any?(rows, fn row ->
          elem(row, 0) === origin.query.name and elem(row, 1) === origin.query.ref
        end),
        do: Map.put(origin, :port, port)
  end

  defp committed_before(commits, key, before) do
    commits
    |> Enum.filter(&(&1.index < before))
    |> Enum.sort_by(& &1.index)
    |> Map.new(&{Map.fetch!(&1, key), &1})
  end

  defp cache_cut(nil, _tables), do: %{table: nil, rows: [], present?: false}

  defp cache_cut(table, tables) do
    commit = Map.fetch!(tables, table)
    %{table: table, rows: commit.rows, present?: commit.present?}
  end

  # These versions come from the one directional reassembly, before its final
  # completeness checks. Keep partial bytes and their spans together with the
  # exact protocol machine that consumed the completed frames at that point.
  defp stream_cut(initial, versions, before, field) do
    versions
    |> Enum.filter(&(&1.index < before))
    |> Enum.reduce(initial, fn version, connections ->
      Map.put(connections, version.port, Map.fetch!(version, field))
    end)
  end

  # Decoder factories are native description facts. Keep all completed origins,
  # including queries later evicted from a cache; active descriptors are selected
  # separately by the cut's committed native table rows.
  defp descriptor_cut(initial, proof, before) do
    additions =
      for {index, %{query: %Postgrex.Query{ref: ref} = query, origin: {factory, _}}} <-
            proof.decoders.query_outputs,
          index < before and not is_nil(ref),
          {:ok, input} <- [Map.fetch(proof.decoders.query_inputs, factory)],
          root = Map.fetch!(proof.native.pairs, input.root).source,
          {_, :call, {_, _, arguments}} = root.event,
          %{sock: sock} <- [List.last(arguments)],
          port = NativeTransport.physical_port(proof.native, sock),
          source = Map.fetch!(proof.native.pairs, factory).returned,
          do: %{
            index: index,
            mfa: source.mfa,
            path: [3, 1],
            sock: sock,
            port: port,
            query: query,
            parameters: input.param_oids,
            columns: descriptor_columns(input.fields)
          }

    (initial ++ Enum.sort_by(additions, & &1.index))
    |> Map.new(&{{&1.sock, &1.query.ref}, &1})
    |> Map.values()
  end

  defp descriptor_columns(nil), do: nil

  defp descriptor_columns(fields) do
    for row_field(
          name: name,
          table_oid: table,
          column: number,
          type_oid: oid,
          type_size: width,
          type_mod: modifier,
          format: format
        ) <- fields,
        do: {name, {:table_oid, table}, number, oid, width, modifier, format}
  end

  defp pool_clock_cut(historical, connections, pairs, before) do
    origins = Map.merge(historical.connections, connections)

    pairs
    |> Map.values()
    |> Enum.filter(&(&1.returned.index < before))
    |> Enum.sort_by(& &1.returned.index)
    |> Enum.reduce(historical.pool_clocks, &pool_clock(&1, &2, origins))
  end

  defp pool_clock(
         %{
           source: %{
             event: {_, :call, {:ets, :give_away, [holder, pool, {:checkin, _queue, clock}]}}
           },
           returned: %{event: {_, :return_from, _, true}}
         },
         clocks,
         origins
       ) do
    case Map.fetch(origins, holder) do
      {:ok, %{pool: ^pool}} -> Map.put(clocks, holder, clock)
      _ -> clocks
    end
  end

  defp pool_clock(_pair, clocks, _origins), do: clocks

  defp transport(%{sock: {:gen_tcp, port}}) do
    owner =
      case Port.info(port, :connected) do
        {:connected, owner} -> owner
        nil -> :closed
      end

    %{port: port, port_owner: owner}
  end

  defp transport(%{sock: {:ssl, socket}}) do
    binding = ConnectionTls.bind(socket)
    %{port: binding.port, port_owner: binding.owner, tls: binding}
  end

  defp descriptors(%{protocol: protocol} = connection, origins) do
    queries = if protocol.queries, do: readable(protocol.queries), else: []

    descriptors = active_descriptors(origins, protocol, queries, connection.port)

    connection
    |> Map.put(:descriptors, descriptors)
    |> Map.put(:query_cache, %{table: protocol.queries, rows: queries})
  end

  defp readable(table) do
    :ets.tab2list(table)
  rescue
    ArgumentError -> []
  end
end
