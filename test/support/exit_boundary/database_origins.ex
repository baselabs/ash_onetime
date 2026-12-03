# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.DatabaseOrigins do
  alias AshOnetime.Store.Claim
  alias AshOnetime.Test.ExitBoundary.Capture
  alias AshOnetime.Test.ExitBoundary.Compiled
  alias AshOnetime.Test.ExitBoundary.HostCall
  alias AshOnetime.Test.ExitBoundary.Registry
  alias AshOnetime.Test.ExitBoundary.Scenarios
  @moduledoc false
  @epoch ~U[2000-01-01 00:00:00.000000Z]

  # The Store's statement arm: the complete SQL store_query passes to Ecto.Adapters.SQL.query/4,
  # read from the installed Store. Its $1 is the bound from store_time.
  def arm_statement?(sql), do: is_binary(sql) and sql === arm_statement()

  def arm_statement do
    Compiled.call_literal(
      AshOnetime.Store.Postgres,
      {:store_query, 4},
      {Ecto.Adapters.SQL, :query, 4},
      1
    )
  end

  # clocks is the side's O3 result: it carries each arm query instance's bound.
  def build(events, side, clocks) do
    history = Map.get(side, :prior_database)
    prior = if history, do: Map.values(history.rows), else: []

    prior =
      prior ++
        Enum.map(Map.get(side, :claim_origins, []), &claim_row/1)

    rows = Map.new(prior, fn row -> {{uuid(row["id"]), row["state"]}, row} end)

    initial = %{
      host_owned: HostCall.addresses(events),
      roles: Map.new(events, &{&1.pid, &1.role}),
      query_contexts: sql_contexts(events),
      relations: side.historical.relations,
      statements: Registry.database_statements(),
      rows: rows,
      latest: Map.new(prior, &{uuid(&1["id"]), &1}),
      peer_rows: if(history, do: history.peer_rows, else: %{}),
      peer_current: %{},
      outcome_probe_sql: Scenarios.outcome_probe_sql(side.prefix),
      outcome_pending: %{},
      outcome_writes: if(history, do: history.outcome_writes, else: %{}),
      outcomes: if(history, do: history.outcomes, else: %{}),
      slots: %{},
      errors: [],
      dates: %{},
      date_origins: %{},
      wire_ports: %{},
      last_rows: %{},
      source_rows: %{},
      releases: %{},
      wire_sql: %{},
      claim_binds: %{},
      payload_dates: if(history, do: history.payload_dates, else: %{}),
      date_checkpoints: %{},
      date_binds: %{},
      arm_instances: arm_instances(events),
      arm_bounds: clocks.arm_bounds,
      payload_children: side.historical.payload_children
    }

    state = Enum.reduce(events, initial, &event/2)
    parameter_copies(events, state)
  end

  defp claim_row(claim), do: Map.new(Map.from_struct(claim), &claim_field/1)
  defp claim_field({:state, value}), do: {"state", Atom.to_string(value)}
  defp claim_field({key, value}), do: {Atom.to_string(key), value}

  def project(event, address, state), do: project_at(event, address, [], state)

  def project_at(event, address, base, state),
    do:
      walk(event, base, fn value, path ->
        case Map.fetch(state.slots, {address, path}) do
          {:ok, token} -> {:replace, token}
          :error -> {:descend, value}
        end
      end)

  def claim(claim, state) do
    case Map.fetch(state.rows, {claim.id, Atom.to_string(claim.state)}) do
      {:ok, row} ->
        fields =
          for name <- state.statements.claim.clocks,
              into: %{},
              do: {String.to_existing_atom(name), row[name]}

        fields = Map.put(fields, :response_partition, row["response_partition"])
        {:ok, fields}

      :error ->
        :error
    end
  end

  defp event(e, s) do
    s =
      case wire_port(e.event) do
        port when is_port(port) -> put_in(s.wire_ports[e.role], port)
        _ -> s
      end

    s = release(e, s)
    s = outcome_result(e, s)
    s = date_flow(e, s)
    s = put_in(s.date_checkpoints[Capture.address(e)], Map.get(s.dates, e.role))
    s = wire_rows(e, s)

    s =
      case e.event do
        {_, :call, {AshOnetime.Store.Postgres, function, [:idempotency, row]}}
        when function in [:decode_claim, :decode_selected_claim] ->
          result_row(row, [2, 2, 1], e, s)

        _ ->
          s
      end

    if MapSet.member?(s.host_owned, Capture.address(e)),
      do: s,
      else: typed_copies(e.event, [], e, s)
  end

  defp wire_rows(%{message_address: {:connection_message, port, _, _}} = e, s) do
    owner = Map.get(s.roles, Map.get(e, :wire_owner), e.role)
    s = put_in(s.wire_ports[owner], port)
    data_rows(e.event, [], %{e | role: owner}, s)
  end

  defp wire_rows(e, s) do
    if wire_event?(e.event), do: data_rows(e.event, [], e, s), else: s
  end

  # First bind the date flowing through the completion to its native SELECT.
  # Every downstream SQL copy is then keyed by that statement and claim id.
  defp date_flow(
         %{event: {_, :call, {AshOnetime.Store.Postgres, :insert_payload, [_, date, id, _]}}} = e,
         s
       ) do
    expected = Map.get(s.dates, e.role)
    s = checked(s, e, [2, 2, 1], date, expected, :payload_date_argument)
    %{s | payload_dates: Map.put_new(s.payload_dates, uuid(id), expected)}
  end

  defp date_flow(
         %{event: {_, :call, {AshOnetime.Store.Postgres, :update_complete, [_, claim, date | _]}}} =
           e,
         s
       ),
       do: checked(s, e, [2, 2, 2], date, payload_date(s, claim.id), :completion_date_argument)

  defp date_flow(
         %{event: {_, :return_from, {AshOnetime.Store.Postgres, :database_date, 2}, {:ok, date}}} =
           e,
         s
       ),
       do: checked(s, e, [3, 1], date, Map.get(s.dates, e.role), :database_date_return)

  defp date_flow(%{event: {_, :call, {module, function, args}}} = e, s) do
    case completion_date_slot(module, function) do
      {:ok, index} ->
        checked(
          s,
          e,
          [2, 2, index],
          Enum.fetch!(args, index),
          s.dates[e.role],
          :completion_date_frame
        )

      :not_called ->
        s
    end
  end

  defp date_flow(_, s), do: s

  defp completion_date_slot(AshOnetime.Store.Postgres = module, function) do
    if String.starts_with?(Atom.to_string(function), "-complete_transaction/7-fun-") do
      slots =
        for {callee, arity, argument} <- [{:insert_payload, 4, 1}, {:update_complete, 7, 2}],
            {:ok, index} <- [
              Compiled.captured_argument(
                module,
                function,
                callee,
                arity,
                argument
              )
            ],
            do: index

      case slots do
        [index] -> {:ok, index}
        [] -> :not_called
        _ -> raise "ambiguous completion clock capture"
      end
    else
      :not_called
    end
  end

  defp completion_date_slot(_, _), do: :not_called

  def payload_date(s, id) do
    case Map.fetch(s.payload_dates, uuid(id)) do
      {:ok, date} ->
        date

      :error ->
        case Map.fetch(s.rows, {uuid(id), "complete"}) do
          {:ok, row} -> row["response_partition"]
          :error -> :missing_payload_date_origin
        end
    end
  end

  def payload_snapshot(table, row, s) do
    parent = s.statements.payload.table

    if table == parent or table in s.payload_children do
      expected = payload_date(s, row["claim_id"])

      payload_snapshot_date(table, row, s, parent, expected)
    else
      {:ok, table, row}
    end
  end

  defp payload_snapshot_date(table, row, s, parent, %Date{} = expected) do
    monthly = Registry.payload_partition(expected)
    child = if monthly in s.payload_children, do: monthly, else: parent <> "_default"
    expected_table = if table == parent, do: parent, else: child

    if table == expected_table and row["partition_date"] === expected do
      relation = if table == parent, do: parent, else: {:database_relation, :payload_child}

      {:ok, relation,
       Map.put(row, "partition_date", {:database_expression, :payload_date_snapshot})}
    else
      {:error, {table, row["partition_date"]}, {expected_table, expected}}
    end
  end

  defp payload_snapshot_date(_table, row, _s, _parent, expected),
    do: {:error, row["partition_date"], expected}

  # Statements with a bind that copies a declared origin: the payload date at a
  # position, keyed by the claim id at identity, or the Store arm's bound at $1,
  # keyed by the arm query instance that carries it.
  defp copy_statement(sql) when is_binary(sql) do
    cond do
      String.starts_with?(sql, "INSERT INTO ") and
          String.contains?(sql, "ash_onetime_response_payloads") ->
        {:date, 1, 2}

      String.starts_with?(sql, "UPDATE ") and String.contains?(sql, "SET state = 'complete'") ->
        {:date, 0, 7}

      arm_statement?(sql) ->
        {:bound, 0}

      true ->
        nil
    end
  end

  defp copy_statement(_), do: nil

  # The arm query instance an event belongs to: the innermost open
  # Ecto.Adapters.SQL.query/4 call on its owning process, when that call is an arm.
  # Wire messages carry the native index of the transport event that owner made,
  # so they fall inside the call that sent or received them.
  def arm_instances(events) do
    {instances, _open} =
      Enum.reduce(events, {%{}, %{}}, fn e, {instances, open} ->
        owner = event_owner(e)
        open = open_query(e, open)

        instances =
          case Map.get(open, owner, []) do
            [index | _] when is_integer(index) -> Map.put(instances, Capture.address(e), index)
            _ -> instances
          end

        {instances, close_query(e, open)}
      end)

    instances
  end

  defp open_query(%{event: {pid, :call, {Ecto.Adapters.SQL, :query, [_, sql, _, _]}}} = e, open),
    do: Map.update(open, pid, [arm_index(sql, e)], &[arm_index(sql, e) | &1])

  defp open_query(_e, open), do: open

  defp close_query(%{event: {pid, tag, {Ecto.Adapters.SQL, :query, 4}, _}}, open)
       when tag in [:return_from, :exception_from],
       do: Map.update(open, pid, [], &Enum.drop(&1, 1))

  defp close_query(_e, open), do: open

  defp arm_index(sql, e), do: if(arm_statement?(sql), do: e.index)

  defp event_owner(%{wire_owner: owner}) when is_pid(owner), do: owner

  defp event_owner(%{event: {port, :receive, {owner, {:command, _}}}})
       when is_port(port) and is_pid(owner),
       do: owner

  defp event_owner(%{event: {port, :send, _, owner}}) when is_port(port) and is_pid(owner),
    do: owner

  defp event_owner(%{event: event}), do: elem(event, 0)

  # The bound of the arm instance carrying an event, or :error when that event has no
  # open arm instance or the instance has no O3 bound. A missing origin is never a value.
  defp arm_origin(s, address) do
    with {:ok, instance} <- Map.fetch(s.arm_instances, address),
         {:ok, {:ok, bound}} <- Map.fetch(s.arm_bounds, instance) do
      {:ok, bound}
    else
      _ -> :error
    end
  end

  defp parameter_bound({:bind_column, _, _, _, raw}), do: value(raw)

  defp parameter_bound(raw) do
    case encoded_bytes(raw) do
      <<bound::signed-64>> -> bound
      other -> other
    end
  end

  defp wire_date_bind(sql, binds, e, s) do
    case copy_statement(sql) do
      {:bound, position} ->
        wire_bound_bind(binds, position, e, s)

      {:date, position, identity} ->
        id = binds |> Enum.at(identity) |> parameter_uuid()
        expected = payload_date(s, id)
        actual = binds |> Enum.at(position) |> elem(4) |> value()

        s =
          if actual === expected,
            do: s,
            else: failure(s, e, :database_date_bind, actual, expected)

        put_in(s.date_binds[{sql, id}], expected)

      nil ->
        s
    end
  end

  defp wire_bound_bind(binds, position, e, s) do
    with {:ok, expected} <- arm_origin(s, Capture.address(e)),
         {:bind_column, _, _, _, raw} <- Enum.at(binds, position) do
      actual = value(raw)
      if actual === expected, do: s, else: failure(s, e, :store_bound_bind, actual, expected)
    else
      _ -> failure(s, e, :store_bound_bind, binds, :arm_bound)
    end
  end

  defp parameter_uuid({:bind_column, _, _, _, raw}), do: raw |> value() |> uuid()

  defp parameter_uuid(value) do
    case encoded_bytes(value) do
      <<_::128>> = binary -> uuid(binary)
      other -> uuid(other)
    end
  end

  defp encoded_bytes(%Date{} = date), do: date
  defp encoded_bytes(value) when is_binary(value) and byte_size(value) in [16, 36], do: value

  defp encoded_bytes(value) do
    case IO.iodata_to_binary(value) do
      <<n::signed-32, bytes::binary-size(n)>> -> bytes
      bytes -> bytes
    end
  rescue
    ArgumentError -> value
  end

  defp parameter_date({:bind_column, _, _, _, raw}), do: value(raw)
  defp parameter_date(%Date{} = date), do: date

  defp parameter_date(raw) do
    case encoded_bytes(raw) do
      <<days::signed-32>> -> Date.add(~D[2000-01-01], days)
      other -> other
    end
  end

  def sql({_, :call, {AshOnetime.Store.Postgres, f, [_target, sql | _]}})
      when f in [:query_claim, :dispatched_query, :store_query] and is_binary(sql), do: sql

  def sql({_, :call, {AshOnetime.Store.Postgres, :select_claim_result, [_, _, sql, _]}}),
    do: sql

  def sql({_, :call, {m, f, [_repo, sql, _params, _opts]}})
      when m in [Ecto.Adapters.SQL, Postgrex] and f in [:query, :query!],
      do: IO.iodata_to_binary(sql)

  def sql({_, :call, {Postgrex, :prepare_execute, [_conn, _name, statement, _params, _opts]}}),
    do: IO.iodata_to_binary(statement)

  def sql(value), do: find_query(value)
  defp find_query(%Postgrex.Query{statement: sql}), do: IO.iodata_to_binary(sql)
  defp find_query(%DBConnection.LogEntry{query: query}), do: find_query(query)
  defp find_query(%{type: :ecto_sql_query, query: sql}), do: sql
  defp find_query({:parse, _name, sql, _count, _types}), do: sql
  defp find_query(value) when is_tuple(value), do: value |> Tuple.to_list() |> find_query()
  defp find_query([h | t]), do: find_query(h) || find_query(t)
  defp find_query(_), do: nil

  # SQL qualification has call lifetime. A logging closure has parameters but
  # no statement, so it belongs to its enclosing actual driver query instance.
  # Never carry the last statement into the next call on a reused connection.
  def sql_contexts(events) do
    {contexts, _open} =
      Enum.reduce(events, {%{}, %{}}, fn e, {contexts, open} ->
        scope = Map.get(open, e.pid, [])

        scope =
          open_query_scope(e, scope)

        statement =
          Map.get(e, :wire_sql) || sql(e.event) ||
            case scope do
              [{_, statement} | _] -> statement
              [] -> nil
            end

        scope =
          case {e.event, scope} do
            {{_, tag, mfa, _}, [{mfa, _} | rest]}
            when tag in [:return_from, :exception_from] ->
              rest

            _ ->
              scope
          end

        {Map.put(contexts, Capture.address(e), statement), Map.put(open, e.pid, scope)}
      end)

    contexts
  end

  defp open_query_scope(%{event: {_, :call, _}} = e, scope),
    do: if(query_frame?(e.mfa), do: [{e.mfa, sql(e.event)} | scope], else: scope)

  defp open_query_scope(_e, scope), do: scope

  defp query_frame?({m, f, 4})
       when m in [Ecto.Adapters.SQL, Postgrex] and f in [:query, :query!], do: true

  defp query_frame?({Postgrex, :prepare_execute, 5}), do: true
  defp query_frame?({Postgrex, :execute, 4}), do: true
  defp query_frame?({DBConnection, f, 4}) when f in [:prepare_execute, :execute], do: true

  defp query_frame?({AshOnetime.Store.Postgres, f, _})
       when f in [:query_claim, :dispatched_query, :store_query, :select_claim_result], do: true

  defp query_frame?(_), do: false

  defp parameter_copies(events, s) do
    contexts = sql_contexts(events)

    Enum.reduce(events, s, fn e, s ->
      statement = Map.fetch!(contexts, Capture.address(e))

      s =
        Enum.reduce(parameter_paths(e.mfa), s, fn path, acc ->
          copied_parameters(at(e.event, path), path, statement, e, acc)
        end)

      nested_copies(e.event, [], statement, e, s)
    end)
  end

  def parameter_paths({AshOnetime.Store.Postgres, f, _})
      when f in [:query_claim, :dispatched_query, :store_query], do: [[2, 2, 2]]

  def parameter_paths({AshOnetime.Store.Postgres, :select_claim_result, 4}), do: [[2, 2, 3]]

  def parameter_paths({m, f, 4})
      when m in [Ecto.Adapters.SQL, Postgrex] and f in [:query, :query!], do: [[2, 2, 2]]

  def parameter_paths({Postgrex, :prepare_execute, 5}), do: [[2, 2, 3]]
  def parameter_paths({Postgrex, :execute, 4}), do: [[2, 2, 2]]

  def parameter_paths({DBConnection, f, 4}) when f in [:prepare_execute, :execute],
    do: [[2, 2, 2]]

  def parameter_paths({DBConnection, :log, a}) when a in [4, 5], do: [[2, 2, 3]]
  def parameter_paths({DBConnection.LogEntry, :new, 5}), do: [[2, 2, 2]]
  def parameter_paths({Ecto.Adapters.SQL, :log, 5}), do: [[2, 2, 2]]
  def parameter_paths({:telemetry, :execute, 3}), do: [[2, 2, 2, :params]]
  def parameter_paths({:telemetry, :do_execute, 4}), do: [[2, 2, 3, :params]]
  def parameter_paths({Postgrex.Protocol, :handle_execute, 4}), do: [[2, 2, 1]]
  def parameter_paths(_), do: []

  defp copied_parameters(parameters, path, sql, e, s) when is_list(parameters) do
    case parameter_copy(copy_statement(sql), parameters, e, s) do
      {:ok, kind, position, expected} ->
        raw = Enum.at(parameters, position)

        at =
          if match?({:bind_column, _, _, _, _}, raw),
            do: path ++ [position, 4],
            else: path ++ [position]

        encoded? = e.mfa == {Postgrex.Protocol, :handle_execute, 4} and path == [2, 2, 1]

        actual =
          if encoded? or match?({:bind_column, _, _, _, _}, raw),
            do: decoded_parameter(kind, raw),
            else: raw

        check_parameter_copy(kind, encoded?, s, e, at, actual, expected)

      {:missing, rule} ->
        failure(s, e, {rule, path}, parameters, :arm_bound)

      :none ->
        s
    end
  end

  # Every declared parameter-list location of a call in an arm carries the arm's $1.
  defp copied_parameters(parameters, path, sql, e, s) do
    if match?({_, :call, _}, e.event) and match?({:bound, _}, copy_statement(sql)),
      do: failure(s, e, {:store_bound_parameters, path}, parameters, :arm_bound),
      else: s
  end

  defp parameter_copy({:date, position, identity}, parameters, _e, s)
       when length(parameters) > position and length(parameters) > identity do
    id = parameters |> Enum.at(identity) |> parameter_uuid()
    {:ok, :date, position, payload_date(s, id)}
  end

  defp parameter_copy({:bound, position}, parameters, _e, _s) when length(parameters) <= position,
    do: {:missing, :store_bound_parameter}

  defp parameter_copy({:bound, position}, _parameters, e, s) do
    case arm_origin(s, Capture.address(e)) do
      {:ok, bound} -> {:ok, :bound, position, bound}
      :error -> {:missing, :store_bound_origin}
    end
  end

  defp parameter_copy(_statement, _parameters, _e, _s), do: :none

  defp decoded_parameter(:date, raw), do: parameter_date(raw)
  defp decoded_parameter(:bound, raw), do: parameter_bound(raw)

  defp check_parameter_copy(:date, true, s, e, _path, actual, expected),
    do:
      if(actual === expected,
        do: s,
        else: failure(s, e, :encoded_database_date_copy, actual, expected)
      )

  defp check_parameter_copy(:date, false, s, e, path, actual, expected),
    do: checked(s, e, path, actual, expected, :database_date_bind_copy)

  defp check_parameter_copy(:bound, true, s, e, _path, actual, expected),
    do:
      if(actual === expected,
        do: s,
        else: failure(s, e, :encoded_store_bound_copy, actual, expected)
      )

  defp check_parameter_copy(:bound, false, s, e, path, actual, expected),
    do: checked(s, e, path, actual, expected, :store_bound_bind_copy)

  defp nested_copies(%DBConnection.LogEntry{params: params} = value, path, sql, e, s) do
    s = copied_parameters(params, path ++ [:params], sql, e, s)
    nested_copies(Map.delete(Map.from_struct(value), :params), path, sql, e, s)
  end

  defp nested_copies({:cast_params, params}, path, sql, e, s),
    do: copied_parameters(params, path ++ [1], sql, e, s)

  defp nested_copies(
         {:data_column, statement, {_, binds}, _, _, _, _, _, _, _},
         path,
         _sql,
         e,
         s
       ) do
    if wire_copy?(e),
      do: copied_parameters(binds, path ++ [2, 1], statement, e, s),
      else: s
  end

  defp nested_copies({:bind, _, _, _, binds, _}, path, sql, e, s),
    do: if(wire_copy?(e), do: copied_parameters(binds, path ++ [4], sql, e, s), else: s)

  defp nested_copies(fun, path, sql, e, s) when is_function(fun) do
    info = Map.new(Function.info(fun))
    base = path ++ [:function, :env]

    s =
      Enum.reduce(Registry.function_slots(info.module, info.name), s, fn
        {index, :parameters}, acc ->
          copied_parameters(Enum.fetch!(info.env, index), base ++ [index], sql, e, acc)

        _, acc ->
          acc
      end)

    s =
      case completion_date_slot(info.module, info.name) do
        {:ok, index} ->
          checked(
            s,
            e,
            base ++ [index],
            Enum.fetch!(info.env, index),
            s.date_checkpoints[Capture.address(e)],
            :completion_date_environment
          )

        :not_called ->
          s
      end

    nested_copies(info.env, base, sql, e, s)
  end

  defp nested_copies(value, path, sql, e, s) when is_map(value),
    do:
      Enum.reduce(Map.to_list(value), s, fn {key, item}, acc ->
        nested_copies(item, path ++ [key], sql, e, acc)
      end)

  defp nested_copies(value, path, sql, e, s) when is_tuple(value),
    do: value |> Tuple.to_list() |> nested_copies(path, sql, e, s)

  defp nested_copies(value, path, sql, e, s) when is_list(value) do
    nested_list(value, path, sql, e, s, 0)
  end

  defp nested_copies(_, _, _, _, s), do: s
  defp nested_list([], _, _, _, s, _), do: s

  defp nested_list([h | t], path, sql, e, s, n),
    do: nested_list(t, path, sql, e, nested_copies(h, path ++ [n], sql, e, s), n + 1)

  defp nested_list(tail, path, sql, e, s, n), do: nested_copies(tail, path ++ [n], sql, e, s)

  def date_copy(value, parameters, sql, s) do
    case copy_statement(sql) do
      {:date, _position, identity} ->
        id = parameters |> Enum.at(identity) |> parameter_uuid()
        expected = payload_date(s, id)
        {parameter_date(value), expected}

      _ ->
        {value, :not_a_database_date_copy}
    end
  end

  # The comparator's decoded handle_execute value: an int8 payload without its prefix.
  # Returns the decoded value and {:ok, bound} or :error for a missing origin.
  def bound_copy(<<bound::signed-64>>, address, s), do: {bound, arm_origin(s, address)}
  def bound_copy(value, address, s), do: {value, arm_origin(s, address)}

  defp at(value, []), do: value
  defp at(value, [key | path]) when is_tuple(value), do: at(elem(value, key), path)
  defp at(value, [key | path]) when is_list(value), do: at(Enum.at(value, key), path)
  defp at(value, [key | path]) when is_map(value), do: at(Map.get(value, key), path)
  defp at(_, _), do: nil

  defp release(
         %{event: {_, :call, {AshOnetime.Store.Postgres, :release_query, [target, reference]}}} =
           e,
         s
       ) do
    # Release has no RETURNING clause. Its first subsequent SELECT is the native
    # wire origin of the new deadline; the paired UPDATE, binds and prior row close
    # its content route. No server timestamp is inferred from the deadline.
    rows =
      for {id, row} <- s.latest,
          row["logical_partition"] == target.logical_partition and
            row["hold_reference"] == reference,
          into: %{},
          do: {id, %{prior: row, source: e.index}}

    %{s | releases: Map.merge(s.releases, rows)}
  end

  defp release(_, s), do: s

  defp data_rows({:parse, _name, sql, _count, _types}, _path, e, s),
    do: put_in(s.wire_sql[e.role], sql)

  defp data_rows({:bind, _portal, _statement, _formats, binds, _result_formats}, _path, e, s) do
    sql = Map.get(e, :wire_sql) || Map.get(s.wire_sql, e.role)
    s = wire_date_bind(sql, binds, e, s)
    s = outcome_bind(sql, binds, e, s)

    if is_binary(sql) and String.starts_with?(sql, "INSERT INTO ") and
         String.contains?(sql, "ash_onetime_idempotency_claims") and length(binds) == 15 do
      {:bind_column, 1, 2950, _, id} = hd(binds)
      {:bind_column, 7, 20, _, retention} = Enum.at(binds, 6)
      key = {sql, uuid(value(id))}

      case Map.fetch(s.claim_binds, key) do
        {:ok, ^retention} -> s
        {:ok, previous} -> failure(s, e, :claim_bind_copy, retention, previous)
        :error -> put_in(s.claim_binds[key], retention)
      end
    else
      s
    end
  end

  defp data_rows({:data_row, columns}, path, e, s) when is_list(columns) and columns != [] do
    {:data_column, sql, {_ordinal, binds}, _, _, _, _, _, _, _} = hd(columns)

    row =
      Map.new(columns, fn {:data_column, _, _, _, name, _, _, _, _, value} ->
        {name, value(value)}
      end)

    cond do
      claim_wire_row?(columns, row, s) ->
        claim_wire_row(columns, row, sql, binds, path, e, s)

      sql == s.outcome_probe_sql ->
        outcome_wire_row(columns, row, sql, binds, path, e, s)

      peer_wire_row?(columns, row, s) ->
        peer_wire_row(columns, row, sql, binds, path, e, s)

      sql in s.statements.date.statements and Map.keys(row) == s.statements.date.columns[sql] ->
        date_wire_row(columns, row, sql, binds, path, e, s)

      true ->
        s
    end
  end

  defp data_rows(value, path, e, s) when is_map(value),
    do:
      Enum.reduce(Map.to_list(value), s, fn {key, item}, acc ->
        data_rows(item, path ++ [key], e, acc)
      end)

  defp data_rows(value, path, e, s) when is_tuple(value),
    do:
      value
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.reduce(s, fn {item, n}, acc -> data_rows(item, path ++ [n], e, acc) end)

  defp data_rows(value, path, e, s) when is_list(value), do: data_list(value, path, e, s, 0)
  defp data_rows(_, _, _, s), do: s

  defp claim_wire_row?(columns, row, s),
    do:
      relation(Enum.take(columns, length(s.statements.claim.columns)), s) ==
        s.statements.claim.table and Enum.all?(s.statements.claim.columns, &Map.has_key?(row, &1))

  defp peer_wire_row?(columns, row, s),
    do:
      relation(columns, s) in s.statements.peer.tables and
        Map.has_key?(row, "operation_key") and Map.has_key?(row, "inserted_at")

  defp claim_wire_row(columns, row, sql, binds, path, e, s) do
    row = Map.take(row, s.statements.claim.columns)
    {expected, s} = row_origin(row, sql, binds, e, s)

    s =
      Enum.with_index(columns)
      |> Enum.reduce(s, &claim_wire_column(&1, &2, expected, path, e))

    s =
      if String.contains?(sql, "LEFT JOIN ") and row["state"] == "complete" do
        n = Enum.find_index(columns, &(elem(&1, 4) == "response_partition"))

        checked(
          s,
          e,
          path ++ [1, n, 9],
          row["response_partition"],
          payload_date(s, row["id"]),
          :joined_payload_date_column
        )
      else
        s
      end

    s
    |> put_in([:last_rows, e.role], expected)
    |> put_in([:source_rows, {e.role, sql}], expected)
  end

  defp claim_wire_column(
         {{:data_column, _, _, _, name, _, _, _, _, raw}, n},
         s,
         expected,
         path,
         e
       ) do
    if name in s.statements.claim.clocks or name == "response_partition",
      do: checked(s, e, path ++ [1, n, 9], value(raw), expected[name], {:database_column, name}),
      else: s
  end

  defp outcome_wire_row(columns, row, _sql, _binds, path, e, s) do
    origin_relation = relation(Enum.take(columns, 4), s)

    s =
      if origin_relation == s.statements.outcome.table,
        do: s,
        else: failure(s, e, :outcome_clock_source, origin_relation, s.statements.outcome.table)

    key = outcome_key(row)

    case Map.fetch(s.outcome_writes, key) do
      {:ok, write} ->
        s =
          if row["outcome"] == write.outcome,
            do: s,
            else: failure(s, e, :outcome_value_copy, row["outcome"], write.outcome)

        source = Map.get(s.outcomes, key, row)
        s = put_in(s.outcomes[key], source)
        n = Enum.find_index(columns, &(elem(&1, 4) == "recorded_at"))

        checked(
          s,
          e,
          path ++ [1, n, 9],
          row["recorded_at"],
          source["recorded_at"],
          :outcome_clock
        )

      :error ->
        failure(s, e, :outcome_without_insert, key, :successful_native_outcome_insert)
    end
  end

  defp peer_wire_row(columns, row, _sql, _binds, path, e, s) do
    table = relation(columns, s)
    identity = row["event_id"] || uuid(row["operation_key"])
    source = Map.get(s.peer_rows, {table, identity}, row)

    s =
      put_in(s.peer_rows[{table, identity}], source) |> put_in([:peer_current, e.role], table)

    Enum.with_index(columns)
    |> Enum.reduce(s, &peer_wire_column(&1, &2, source, table, path, e))
  end

  defp peer_wire_column(
         {{:data_column, _, _, _, "inserted_at", _, _, _, _, raw}, n},
         s,
         source,
         table,
         path,
         e
       ),
       do:
         checked(
           s,
           e,
           path ++ [1, n, 9],
           value(raw),
           source["inserted_at"],
           {:peer_timestamp, table}
         )

  defp peer_wire_column(_column, s, _source, _table, _path, _e), do: s

  defp date_wire_row(columns, row, sql, _binds, path, e, s) do
    [{name, date}] = Map.to_list(row)
    # The first DataRow of this exact native statement is the origin;
    # mirrored transport and caller returns are later copies of it.
    {:data_column, _, {ordinal, _}, _, _, _, _, _, _, _} = hd(columns)
    key = {Map.get(s.wire_ports, e.role), sql, ordinal}
    source = Map.get(s.date_origins, key, date)
    s = put_in(s.date_origins[key], source)
    s = put_in(s.dates[e.role], source)
    checked(s, e, path ++ [1, 0, 9], date, source, {:database_date, name})
  end

  defp data_list([], _, _, s, _), do: s

  defp data_list([h | t], path, e, s, n),
    do: data_list(t, path, e, data_rows(h, path ++ [n], e, s), n + 1)

  defp data_list(t, path, e, s, n), do: data_rows(t, path ++ [n], e, s)

  def outcome_key(row),
    do: {row["logical_partition"], row["operation_hash"], uuid(row["claim_id"]), row["attempt"]}

  def outcome_snapshot(row, s) do
    case Map.fetch(s.outcomes, outcome_key(row)) do
      {:ok, source} -> source["recorded_at"]
      :error -> :missing_outcome_clock_origin
    end
  end

  defp outcome_bind(sql, binds, _e, s) when is_binary(sql) do
    if String.starts_with?(sql, "INSERT INTO ") and
         String.contains?(sql, "ash_onetime_effect_outcomes") do
      # These are the two declared physical INSERT layouts, not a lookup by a
      # clock value. The claim and attempt independently identify the write.
      {hash, partition, id, attempt, outcome} =
        case Enum.map(binds, &elem(&1, 4)) do
          [id, attempt, outcome] -> {nil, nil, id, attempt, outcome}
          [hash, partition, id, attempt, outcome] -> {hash, partition, id, attempt, outcome}
        end

      write = %{
        key: {value(partition), value(hash), uuid(value(id)), value(attempt)},
        outcome: value(outcome),
        sql: sql
      }

      put_in(s.outcome_pending[write.key], write)
    else
      s
    end
  end

  defp outcome_bind(_, _, _, s), do: s

  defp outcome_result(
         %{
           event:
             {_, :call,
              {AshOnetime.Store.Postgres, :outcome_insert_result,
               [_, claim, {:ok, %Postgrex.Result{num_rows: 1}}]}}
         } = e,
         s
       ) do
    writes =
      for {{_, _, id, attempt}, write} <- s.outcome_pending,
          id == claim.id and attempt == claim.effect_attempt,
          do: write

    case writes do
      [write] ->
        put_in(s.outcome_writes[write.key], write)

      _ ->
        failure(
          s,
          e,
          :outcome_insert_binding,
          {claim.id, claim.effect_attempt},
          :native_wire_bind
        )
    end
  end

  defp outcome_result(_, s), do: s

  defp row_origin(row, sql, binds, e, s) do
    id = uuid(row["id"])
    previous = Map.get(s.latest, id)

    cond do
      String.starts_with?(sql, "INSERT INTO ") and previous == nil ->
        insert_origin(row, sql, binds, e, s, id, previous)

      completing_statement?(sql, previous) ->
        completion_origin(row, sql, binds, e, s, id, previous)

      Map.has_key?(s.releases, id) ->
        released_origin(row, sql, binds, e, s, id, previous)

      previous != nil ->
        remembered_origin(row, sql, binds, e, s, id, previous)

      true ->
        missing_origin(row, sql, binds, e, s, id, previous)
    end
  end

  defp completing_statement?(sql, previous),
    do:
      String.starts_with?(sql, "UPDATE ") and String.contains?(sql, "SET state = 'complete'") and
        previous != nil and previous["state"] == "processing"

  defp insert_origin(row, _sql, binds, _e, s, _id, _previous) do
    # The first wire column is the native transaction-clock origin. The two
    # other columns are expressions of that origin, never new freedoms.
    admitted = row["admitted_at"]
    {:bind_column, 7, 20, _, retention} = Enum.at(binds, 6)

    expected =
      row
      |> Map.put("inserted_at", admitted)
      |> Map.put("retain_until", DateTime.add(admitted, retention, :second))
      |> Map.put(
        "response_retain_until",
        DateTime.add(admitted, bind_value(binds, 10), :second)
      )
      |> Map.put("response_expired_at", nil)

    {expected, remember(s, expected)}
  end

  defp completion_origin(row, sql, binds, e, s, _id, previous) do
    expected =
      row
      |> Map.put("admitted_at", previous["admitted_at"])
      |> Map.put("inserted_at", previous["inserted_at"])

    {expected, s} =
      if String.contains?(sql, "retain_until = statement_timestamp()") do
        external_deadlines(expected, previous, binds, e, s)
      else
        duration = bind_value(binds, 11)

        response =
          if is_nil(duration),
            do: previous["response_retain_until"],
            else: DateTime.add(previous["admitted_at"], duration, :second)

        expected =
          expected
          |> Map.put("retain_until", previous["retain_until"])
          |> Map.put(
            "response_retain_until",
            greatest(previous["response_retain_until"], response)
          )
          |> Map.put("response_expired_at", previous["response_expired_at"])

        {expected, s}
      end

    date = bind_value(binds, 1)
    expected = Map.put(expected, "response_partition", date)
    {expected, remember(s, expected)}
  end

  defp released_origin(row, _sql, _binds, e, s, id, _previous) do
    %{prior: prior} = s.releases[id]

    expected =
      prior
      |> Map.put("hold_reference", nil)
      |> Map.put("retain_until", row["retain_until"])
      |> Map.put(
        "response_retain_until",
        DateTime.add(
          prior["response_retain_until"],
          DateTime.diff(row["retain_until"], prior["retain_until"], :microsecond),
          :microsecond
        )
      )

    s =
      if DateTime.compare(row["retain_until"], prior["retain_until"]) in [:eq, :gt],
        do: s,
        else: failure(s, e, :release_greatest, row["retain_until"], prior["retain_until"])

    s = %{s | releases: Map.delete(s.releases, id)}
    {expected, remember(s, expected)}
  end

  defp remembered_origin(row, _sql, _binds, _e, s, id, previous) do
    expected = Map.get(s.rows, {id, row["state"]}, previous)
    {expected, s}
  end

  defp missing_origin(row, _sql, _binds, e, s, id, _previous) do
    {row, failure(s, e, :missing_prior_row, id, :captured_statement)}
  end

  # The two RETURNING deadlines share one statement clock. Eliminate that
  # clock algebraically: an advanced deadline determines the other by the
  # difference of their COALESCE intervals; a clamped deadline supplies no new
  # origin. This checks the pair without inferring a timestamp and checking it
  # against itself. The trigger's derive-before-clamp branch is included.
  defp external_deadlines(row, prior, binds, e, s) do
    retention = bind_value(binds, 10)
    response_retention = bind_value(binds, 11)
    claim_interval = interval(retention, prior["retain_until"], prior["admitted_at"])

    response_interval =
      interval(
        response_retention || retention,
        prior["response_retain_until"],
        prior["admitted_at"]
      )

    delta = response_interval - claim_interval
    old_claim = prior["retain_until"]
    old_response = prior["response_retain_until"]
    new_claim = row["retain_until"]
    new_response = row["response_retain_until"]

    {expected_claim, expected_response} =
      cond do
        DateTime.compare(new_claim, old_claim) == :gt ->
          raw_response = DateTime.add(new_claim, delta, :microsecond)

          response =
            if raw_response == old_response,
              do:
                DateTime.add(
                  old_response,
                  DateTime.diff(new_claim, old_claim, :microsecond),
                  :microsecond
                ),
              else: greatest(old_response, raw_response)

          {new_claim, response}

        DateTime.compare(new_response, old_response) == :gt ->
          {greatest(old_claim, DateTime.add(new_response, -delta, :microsecond)), new_response}

        true ->
          {old_claim, old_response}
      end

    s =
      checked(
        s,
        e,
        [:completion_deadlines, :retain_until],
        new_claim,
        expected_claim,
        :completion_claim_clamp
      )

    s =
      checked(
        s,
        e,
        [:completion_deadlines, :response_retain_until],
        new_response,
        expected_response,
        :completion_response_expression
      )

    expected =
      row
      |> Map.put("retain_until", expected_claim)
      |> Map.put("response_retain_until", expected_response)
      |> Map.put("response_expired_at", prior["response_expired_at"])

    {expected, s}
  end

  defp interval(nil, deadline, admitted), do: DateTime.diff(deadline, admitted, :microsecond)
  defp interval(seconds, _deadline, _admitted), do: seconds * 1_000_000
  defp greatest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  defp remember(s, row),
    do: %{
      s
      | latest: Map.put(s.latest, uuid(row["id"]), row),
        rows: Map.put(s.rows, {uuid(row["id"]), row["state"]}, row)
    }

  defp bind_value(binds, n), do: binds |> Enum.at(n - 1) |> elem(4) |> value()

  defp result_row(row, path, e, s) do
    id = row |> hd() |> uuid()
    status = Enum.at(row, 6)

    case Map.fetch(s.rows, {id, status}) do
      {:ok, source} ->
        Enum.with_index(s.statements.claim.columns)
        |> Enum.reduce(s, &claim_result_column(&1, &2, row, source, path, e, :decoded_column))

      :error ->
        failure(s, e, :decode_before_wire, id, :wire_row)
    end
  end

  defp typed_copies(%Claim{id: id} = claim, path, e, s) when is_binary(id) do
    case claim(claim, s) do
      {:ok, fields} ->
        Enum.reduce(fields, s, fn {key, expected}, acc ->
          checked(acc, e, path ++ [key], Map.fetch!(claim, key), expected, {:claim_column, key})
        end)

      :error ->
        failure(s, e, :missing_claim_origin, claim.id, :wire_claim)
    end
  end

  defp typed_copies(
         %Postgrex.Result{
           columns:
             [
               "claim_id",
               "attempt",
               "outcome",
               "recorded_at",
               "operation_hash",
               "logical_partition"
             ] = columns,
           rows: rows
         },
         path,
         e,
         s
       )
       when is_list(rows) do
    Enum.with_index(rows)
    |> Enum.reduce(s, fn {values, n}, acc ->
      row = Map.new(Enum.zip(columns, values))

      checked(
        acc,
        e,
        path ++ [:rows, n, 3],
        row["recorded_at"],
        outcome_snapshot(row, s),
        :outcome_clock_copy
      )
    end)
  end

  defp typed_copies(%Postgrex.Result{columns: columns, rows: rows}, path, e, s)
       when is_list(columns) and is_list(rows) do
    cond do
      Enum.take(columns, length(s.statements.claim.columns)) == s.statements.claim.columns ->
        Enum.with_index(rows) |> Enum.reduce(s, &claim_result_row(&1, &2, columns, path, e))

      "operation_key" in columns and "inserted_at" in columns ->
        Enum.with_index(rows) |> Enum.reduce(s, &peer_result_row(&1, &2, columns, path, e))

      columns == s.statements.date.columns[s.query_contexts[Capture.address(e)]] ->
        date_result(rows, path, e, s)

      true ->
        s
    end
  end

  defp typed_copies(value, path, e, s) when is_function(value) do
    {:env, env} = Function.info(value, :env)
    typed_copies(env, path ++ [:function, :env], e, s)
  end

  defp typed_copies(value, path, e, s) when is_map(value),
    do:
      Enum.reduce(Map.to_list(value), s, fn {key, item}, acc ->
        typed_copies(item, path ++ [key], e, acc)
      end)

  defp typed_copies(value, path, e, s) when is_tuple(value),
    do:
      value
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.reduce(s, fn {item, n}, acc -> typed_copies(item, path ++ [n], e, acc) end)

  defp typed_copies(value, path, e, s) when is_list(value), do: typed_list(value, path, e, s, 0)
  defp typed_copies(_, _, _, s), do: s

  defp claim_result_row({row, n}, s, columns, path, e) do
    id = row |> hd() |> uuid()
    status = Enum.at(row, 6)

    case Map.fetch(s.rows, {id, status}) do
      {:ok, source} ->
        s =
          Enum.with_index(s.statements.claim.columns)
          |> Enum.reduce(
            s,
            &claim_result_column(&1, &2, row, source, path ++ [:rows, n], e, :result_column)
          )

        joined_payload_result(s, row, n, columns, path, e)

      :error ->
        failure(s, e, :result_before_wire, id, :wire_row)
    end
  end

  defp joined_payload_result(s, row, n, columns, path, e) do
    if length(columns) > length(s.statements.claim.columns) and Enum.at(row, 6) == "complete",
      do:
        checked(
          s,
          e,
          path ++ [:rows, n, 7],
          Enum.at(row, 7),
          payload_date(s, row |> hd() |> uuid()),
          :joined_payload_date_result
        ),
      else: s
  end

  defp claim_result_column({name, k}, s, row, source, path, e, token) do
    if name in s.statements.claim.clocks or name == "response_partition",
      do: checked(s, e, path ++ [k], Enum.at(row, k), source[name], {token, name}),
      else: s
  end

  defp peer_result_row({values, n}, s, columns, path, e) do
    row = Map.new(Enum.zip(columns, values))
    identity = row["event_id"] || uuid(row["operation_key"])
    table = s.peer_current[e.role]

    case Map.fetch(s.peer_rows, {table, identity}) do
      {:ok, source} ->
        k = Enum.find_index(columns, &(&1 == "inserted_at"))

        checked(
          s,
          e,
          path ++ [:rows, n, k],
          row["inserted_at"],
          source["inserted_at"],
          {:peer_timestamp_copy, table}
        )

      _ ->
        failure(s, e, :peer_before_returning, identity, :wire_row)
    end
  end

  defp date_result(rows, path, e, s) do
    case Map.fetch(s.dates, e.role) do
      {:ok, expected} ->
        checked(s, e, path ++ [:rows, 0, 0], hd(hd(rows)), expected, :database_date_copy)

      :error ->
        s
    end
  end

  defp typed_list([], _, _, s, _), do: s

  defp typed_list([h | t], path, e, s, n),
    do: typed_list(t, path, e, typed_copies(h, path ++ [n], e, s), n + 1)

  defp typed_list(t, path, e, s, n), do: typed_copies(t, path ++ [n], e, s)

  defp checked(s, e, path, actual, expected, token) do
    if actual === expected,
      do: put_in(s.slots[{Capture.address(e), path}], {:database_expression, token}),
      else: failure(s, e, {token, path}, actual, expected)
  end

  defp failure(s, e, rule, actual, expected),
    do: %{
      s
      | errors: [
          %{
            at: Map.take(e, [:mfa, :role, :stack]),
            index: e.index,
            rule: rule,
            actual: actual,
            expected: expected
          }
          | s.errors
        ]
    }

  defp relation(columns, s) do
    tables =
      for {:data_column, _, _, _, _, {:table_oid, oid}, _, _, _, _} <- columns,
          do: Map.get(s.relations, oid, :undeclared_relation)

    case Enum.uniq(tables) do
      [table] -> table
      _ -> :mixed_relations
    end
  end

  # Only the protocol decoder's transport positions may create a wire origin.
  # A tuple with the same tag in a package argument remains an ordinary term.
  defp wire_event?({port, :receive, {_pid, {:command, {:pg_transport, _, _, _}}}}),
    do: is_port(port)

  defp wire_event?({port, :send, {:tcp, port, {:pg_transport, _, _, _}}, _pid}), do: is_port(port)

  defp wire_event?(
         {port, :send, {:inet_async, port, _ref, {:ok, {:pg_transport, _, _, _}}}, _pid}
       ),
       do: is_port(port)

  defp wire_event?({_pid, :receive, {:tcp, port, {:pg_transport, _, _, _}}}), do: is_port(port)

  defp wire_event?({_pid, :receive, {:inet_async, port, _ref, {:ok, {:pg_transport, _, _, _}}}}),
    do: is_port(port)

  defp wire_event?({_pid, :call, {module, function, [port, {:pg_transport, _, _, _} | _]}})
       when module in [:erlang, :erts_internal, :prim_inet, :gen_tcp] and
              function in [:port_command, :send],
       do: is_port(port)

  defp wire_event?({_pid, :return_from, {module, function, _}, {:ok, {:pg_transport, _, _, _}}})
       when module in [:prim_inet, :gen_tcp] and function in [:recv, :recv0], do: true

  defp wire_event?(_), do: false

  # A wire message on either transport: a validated rendered message, TCP or TLS, as
  # wire_rows reads it, or a native TCP transport event.
  defp wire_copy?(%{message_address: {:connection_message, _, _, _}}), do: true
  defp wire_copy?(e), do: wire_event?(e.event)
  defp wire_port({port, :receive, _}) when is_port(port), do: port
  defp wire_port({port, :send, _, _}) when is_port(port), do: port
  defp wire_port({_, :receive, {:tcp, port, _}}), do: port
  defp wire_port({_, :receive, {:inet_async, port, _, _}}), do: port

  defp wire_port({_, :call, {module, function, [port | _]}})
       when module in [:erlang, :erts_internal, :prim_inet, :gen_tcp] and
              function in [:port_command, :send, :recv, :recv0] and is_port(port),
       do: port

  defp wire_port(_), do: :caller_receive
  defp value({:timestamptz, micros}), do: DateTime.add(@epoch, micros, :microsecond)
  defp value({:date, days}), do: Date.add(~D[2000-01-01], days)
  defp value({:uuid, value}), do: value
  defp value(value), do: value
  defp uuid(<<_::128>> = value), do: Ecto.UUID.load!(value)
  defp uuid(value), do: value

  defp walk_list([], _, _, _), do: []

  defp walk_list([h | t], path, fun, n),
    do: [walk(h, path ++ [n], fun) | walk_list(t, path, fun, n + 1)]

  defp walk_list(t, path, fun, n), do: walk(t, path ++ [n], fun)

  defp walk(value, path, fun) do
    case fun.(value, path) do
      {:replace, result} ->
        result

      {:descend, value} when is_map(value) ->
        Map.new(Map.to_list(value), fn {key, item} -> {key, walk(item, path ++ [key], fun)} end)

      {:descend, value} when is_tuple(value) ->
        value
        |> Tuple.to_list()
        |> Enum.with_index()
        |> Enum.map(fn {item, n} -> walk(item, path ++ [n], fun) end)
        |> List.to_tuple()

      {:descend, value} when is_list(value) ->
        walk_list(value, path, fun, 0)

      {:descend, value} ->
        value
    end
  end
end
