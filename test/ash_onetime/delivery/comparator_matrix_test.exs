# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Delivery.ComparatorMatrixTest do
  use AshOnetime.Test.ExitBoundary.ComparatorCase, async: false
  alias AshOnetime.Cache
  alias AshOnetime.Test.ExitBoundary
  alias AshOnetime.Test.Repo

  alias AshOnetime.Test.ExitBoundary.{
    Analysis,
    Codec,
    Comparator,
    Diagnostics,
    Origins,
    Scenarios,
    Search,
    Values
  }

  @finalize_rows Scenarios.rows()
                 |> Enum.filter(&(&1.branch == :finalize_replay))
                 |> Enum.with_index()

  for shard <- 1..2 do
    rows = for {row, index} <- @finalize_rows, rem(index, 2) + 1 == shard, do: row

    @tag :u3
    @tag comparator_control_shard: "finalize-#{shard}"
    test "U3: finalize-to-replay follows a real seal (shard #{shard})", context do
      check_finalize_replay(unquote(Macro.escape(rows)), context)
    end
  end

  defp check_finalize_replay(rows, context) do
    Repo.put_dynamic_repo(context.repo)
    context = with_references(context, rows)

    outcomes =
      for row <- rows, {label, values} <- Values.set() do
        pair = Scenarios.observe(row, values, context)
        comparison = Comparator.compare(pair)

        locations =
          for error <- comparison.errors,
              uniq: true,
              do:
                {case error.at do
                   %{mfa: mfa} -> mfa
                   other -> other
                 end, error.rule,
                 Enum.map(error.path, fn n -> if is_integer(n), do: :element, else: n end)}

        {{row.action, label}, finalize_replay?(pair.run.run), locations}
      end

    failures = for {key, false, _} <- outcomes, do: key
    locations = outcomes |> Enum.flat_map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort()

    IO.puts(
      "U3_FINALIZE_REPLAY" <>
        ": " <> Diagnostics.render(%{pairs: length(rows) * 6, failures: failures}, pretty: true)
    )

    assert failures == []
    assert locations == [], "U3 comparison diverged at #{Diagnostics.render(locations)}"
  end

  defp finalize_replay?(run) do
    events = Enum.map(run.events, & &1.event)

    sealed =
      Enum.find_index(events, fn
        {_, :return_from, {AshOnetime.Delivery, :seal, 2}, :ok} -> true
        _ -> false
      end)

    replay =
      Enum.find_index(events, fn
        {_, :return_from, {AshOnetime.ExternalRecovery, :finalize, 6}, {:replay, _, _}} -> true
        _ -> false
      end)

    done =
      Enum.find_index(events, fn
        {_, :call, {:erlang, :put, [_, {:done, _, :replayed, nil, nil}]}} -> true
        _ -> false
      end)

    sealed != nil and replay != nil and done != nil and sealed < replay and replay < done and
      match?(
        {:ok, _, %AshOnetime.Delivery{outcome: :replayed, values: values}}
        when map_size(values) == 0,
        run.result
      )
  end

  @partition_file Path.expand("../../../.github/test-shards.json", __DIR__)
  @external_resource @partition_file
  @partitions @partition_file |> File.read!() |> Jason.decode!() |> Map.fetch!("matrix_routes")

  @tag :full_matrix
  @tag matrix_route: "retire_def"
  test "C-pos: codec-decode priors compare the completed cache write", context do
    pair = observe(context, row!(:retire, :failure, :codec_decode), Values.set()[:vf])

    for side <- [pair.run, pair.twin] do
      prior = side.prior.run
      caller = prior.snapshot.root

      cache_writes =
        for %{event: {^caller, :call, {Cache, :invoke, [config, :put, _]}}} <- prior.events,
            do: config

      assert [%Cache.Config{module: Cache.Ets, timeout: timeout}] = cache_writes
      assert timeout > ExitBoundary.deadline()

      assert Enum.any?(prior.events, fn event ->
               match?(%{event: {^caller, :return_from, {Cache, :invoke, 3}, {:ok, :ok}}}, event)
             end)

      assert Enum.any?(side.run.events, fn event ->
               match?(
                 %{event: {_, :return_from, {Codec, :decode, 4}, {:error, %AshOnetime.Error{}}}},
                 event
               )
             end)
    end

    assert Diagnostics.safe(Comparator.compare(pair).errors) == []
  end

  @tag :full_matrix
  @tag matrix_route: "retire_def"
  test "C-pos: producer-contract checkout replies can arrive during send", context do
    row = row!(:retire, :producer_failure, :producer_contract)
    pair = observe(context, row, Values.set()[:ve])

    pair = %{
      pair
      | run: place_checkout_reply(pair.run, :early),
        twin: place_checkout_reply(pair.twin, :late)
    }

    assert Diagnostics.safe(Comparator.compare(pair).errors) == []
  end

  defp place_checkout_reply(side, arrival) do
    caller = side.run.snapshot.root
    pool = side.historical.repo_metadata.pid
    events = side.run.events

    %{event: {^caller, :send, {:db_connection, {^caller, lock}, _} = request, ^pool}} =
      Enum.find(events, fn event ->
        match?(
          %{event: {^caller, :send, {:db_connection, {^caller, _}, {:checkout, _, _, _}}, ^pool}},
          event
        )
      end)

    [receipt] =
      Enum.filter(events, fn event ->
        match?(%{event: {^caller, :receive, {:"ETS-TRANSFER", _, ^pool, {^lock, _, _}}}}, event)
      end)

    {before, [returned | rest]} =
      events
      |> List.delete(receipt)
      |> Enum.split_while(fn event ->
        event.event !== {caller, :return_from, {:erlang, :send, 2}, request}
      end)

    # Replay the two native arrivals using the actual request, table, and lock.
    # Only the receipt crosses the caller's return from sending the request.
    reordered =
      case arrival do
        :early -> [%{receipt | stack: returned.stack}, returned | rest]
        :late -> [returned, %{receipt | stack: tl(returned.stack)} | rest]
      end

    put_in(side.run.events, before ++ reordered)
  end

  for partition <- @partitions do
    action = String.to_atom(partition["action"])
    labels = Enum.map(partition["values"], &String.to_atom/1)
    path_indices = partition["path_indices"]
    @tag :full_matrix
    @tag matrix_route: partition["name"]
    test "C-pos: #{partition["name"]}, every path and declared structured tuple", context do
      Repo.put_dynamic_repo(context.repo)
      labels = unquote(Macro.escape(labels))
      values = Keyword.take(Values.set(), labels)
      rows = Enum.filter(Scenarios.rows(), &(&1.action == unquote(action)))

      expected_rows =
        if String.starts_with?(Atom.to_string(unquote(action)), "external_"), do: 18, else: 17

      assert length(rows) == expected_rows
      assert Keyword.keys(values) == labels
      assert length(Enum.uniq_by(rows, &{&1.branch, &1.fault})) == expected_rows
      path_indices = unquote(Macro.escape(path_indices))
      assert Enum.uniq(path_indices) == path_indices
      assert Enum.all?(path_indices, &(&1 in 0..(expected_rows - 1)))
      rows = Enum.map(path_indices, &Enum.fetch!(rows, &1))

      IO.puts(
        "C_POS_FLIPPED_BITS" <> ": " <> Diagnostics.render(Values.flipped_bits(), pretty: true)
      )

      context = with_references(context, rows)

      {residuals, counts} =
        Enum.reduce(rows, {%{}, %{pairs: 0, events: 0}}, fn row, acc ->
          IO.puts(
            "C_POS_ROW" <>
              ": " <> Diagnostics.render({row.action, row.branch, row.fault}, pretty: true)
          )

          Enum.reduce(values, acc, fn {label, tuple}, {all, counts} ->
            result =
              try do
                pair = Scenarios.observe(row, tuple, context)
                comparison = Comparator.compare(pair)

                %{
                  comparison
                  | errors: comparison.errors ++ rule3_errors(pair.run) ++ rule3_errors(pair.twin)
                }
              rescue
                error ->
                  %{
                    events: {0, 0},
                    errors: [
                      %{
                        at: :comparator,
                        rule: :unhandled_capture,
                        path: [],
                        run: {error.__struct__, error, __STACKTRACE__},
                        twin: :completed_comparison
                      }
                    ]
                  }
              catch
                kind, reason ->
                  %{
                    events: {0, 0},
                    errors: [
                      %{
                        at: :comparator,
                        rule: :unhandled_capture,
                        path: [],
                        run: {kind, reason, __STACKTRACE__},
                        twin: :completed_comparison
                      }
                    ]
                  }
              end

            all =
              Enum.reduce(result.errors, all, fn difference, found ->
                at =
                  case difference.at do
                    %{mfa: mfa} -> mfa
                    other -> other
                  end

                key =
                  {at, difference.rule,
                   Enum.map(difference.path, fn n -> if is_integer(n), do: :element, else: n end)}

                case Map.fetch(found, key) do
                  {:ok, old} ->
                    Map.put(found, key, %{old | count: old.count + 1})

                  :error ->
                    Map.put(found, key, %{
                      count: 1,
                      tuple: label,
                      row: row,
                      source: failure_source(difference)
                    })
                end
              end)

            {a, b} = result.events
            counts = %{pairs: counts.pairs + 1, events: counts.events + a + b}
            {all, counts}
          end)
        end)

      IO.puts("C_POS_COUNTS" <> ": " <> Diagnostics.render(counts, pretty: true))
      assert counts.pairs == length(path_indices) * length(labels)

      failures =
        for {{_location, rule, path}, residual} <- Enum.take(Enum.sort(residuals), 4) do
          %{
            row: Map.take(residual.row, [:action, :branch, :fault]),
            tuple: residual.tuple,
            rule: rule,
            path: path,
            at: residual.source,
            length: map_size(residuals)
          }
        end

      assert Diagnostics.safe(failures) == []
    end
  end

  defp failure_source(%{rule: :unhandled_capture, run: {_kind, error, stack}}),
    do: Diagnostics.exit_summary({error, Enum.take(stack, 4)})

  defp failure_source(%{rule: rule, at: at, run: run, twin: twin})
       when rule in [:extra_event, :missing_event, :event_order] and is_map(at) do
    at
    |> Map.take([:mfa, :role, :run_index, :twin_index])
    |> Map.put(:run_event, event_site(run))
    |> Map.put(:twin_event, event_site(twin))
  end

  defp failure_source(%{at: %{mfa: _} = at}),
    do: Map.take(at, [:mfa, :role, :run_index, :twin_index, :reference_index])

  defp failure_source(%{at: at}), do: at

  defp event_site({_, :call, {module, function, args}}) when is_list(args),
    do: {:call, {module, function, length(args)}}

  defp event_site({_, tag, mfa, _}) when tag in [:return_from, :exception_from], do: {tag, mfa}
  defp event_site({_, :receive, message}), do: {:receive, signal_kind(message)}
  defp event_site({_, :send, message, _}), do: {:send, signal_kind(message)}
  defp event_site(event) when is_tuple(event) and tuple_size(event) > 1, do: elem(event, 1)
  defp event_site(_event), do: :absent

  defp signal_kind({:stop, _}), do: :observer_stop
  defp signal_kind({:result, _, _, :post_drain}), do: :observer_result
  defp signal_kind({:control_timer, _}), do: :control_timer
  defp signal_kind({:DOWN, _, :process, _, _}), do: :monitor_down
  defp signal_kind({:"ETS-TRANSFER", _, _, _}), do: :ets_transfer
  defp signal_kind({:timeout, _, _}), do: :timer_expiration
  defp signal_kind({[:alias | ref], _}) when is_reference(ref), do: :alias_reply
  defp signal_kind({ref, _}) when is_reference(ref), do: :reference_reply
  defp signal_kind(_message), do: :other

  defp rule3_errors(side) do
    prior = if side.prior, do: rule3_errors(side.prior), else: []

    coverage =
      for descriptor <- Analysis.unclaimed(side.run.events),
          do: %{
            at: :capture,
            rule: :unclaimed_exit,
            path: [],
            run: descriptor,
            twin: :classified_exit
          }

    found = Search.hits(side)
    indexed = if found == [], do: [], else: Origins.build(side).events

    hits =
      for {class, mfa, index} <- found do
        event = Enum.fetch!(indexed, index)

        %{
          at: %{mfa: mfa, role: event.role, run_index: index, stack: event.stack},
          rule: :raw_canary_exit,
          path: [],
          run: class,
          twin: :no_raw_canary
        }
      end

    prior ++ coverage ++ hits
  end
end
