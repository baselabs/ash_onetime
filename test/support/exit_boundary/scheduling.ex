# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.Scheduling do
  alias AshOnetime.Test.ExitBoundary.Capture
  alias AshOnetime.Test.ExitBoundary.Registry
  @moduledoc false

  # Signal arrival is a scheduling choice; its source and payload are not. Each
  # alternative below consumes a complete protocol instance and keeps its source
  # event. Unmatched events stay in the ordinary per-role comparison.
  def build(indexed, native) do
    events = indexed.events
    transport = if tls = Map.get(native, :tls), do: tls.transport, else: native

    state = %{
      claimed: MapSet.new(),
      moves: %{},
      rewrites: %{},
      errors: [],
      writes: transport.writes,
      write_groups: Enum.group_by(transport.writes, &{&1.port, &1.reference})
    }

    ix = index(events)
    state = Enum.reduce(events, state, &schedule(&1, &2, ix))

    # Move only validated scheduling signals. Their complete payloads continue to
    # compare at the fixed anchor; all other event order is untouched.
    moved =
      MapSet.new(
        for {_anchor, signals} <- state.moves, signal <- signals, do: Capture.address(signal)
      )

    result =
      Enum.flat_map(events, fn e ->
        if MapSet.member?(state.claimed, Capture.address(e)) or
             MapSet.member?(moved, Capture.address(e)) do
          []
        else
          e = Map.get(state.rewrites, Capture.address(e), e)
          before = Map.get(state.moves, {:before, Capture.address(e)}, [])
          after_events = Map.get(state.moves, {:after, Capture.address(e)}, [])
          before ++ [e] ++ after_events
        end
      end)

    %{events: result, errors: Enum.reverse(state.errors)}
  end

  defp schedule(%{event: {caller, :return_from, {:erts_internal, f, 3}, ref}} = e, s, ix)
       when f in [:port_command, :port_control] and is_reference(ref),
       do: deferred(e, caller, f, ref, ix, s)

  defp schedule(%{event: {caller, :receive, {:inet_async, port, id, result}}} = e, s, ix),
    do: async(e, caller, port, id, result, ix, s)

  defp schedule(
         %{event: {caller, :call, {:prim_inet, :send, [port, _data, _options, ref]}}} = e,
         s,
         ix
       )
       when is_port(port) and is_reference(ref),
       do: inet(e, caller, port, ref, ix, s)

  defp schedule(
         %{
           event:
             {caller, :send, {:db_connection, {caller, lock}, {:checkout, _, _, _}} = request,
              pool},
           stack: stack
         } = e,
         s,
         ix
       )
       when is_pid(pool) and is_reference(lock) do
    if {DBConnection.Holder, :checkout, 5} in stack,
      do: checkout_reply(e, caller, pool, lock, request, ix, s),
      else: s
  end

  defp schedule(
         %{
           event: {caller, :send, {:"$gen_call", {caller, tag}, _} = request, server},
           stack: stack
         } = e,
         s,
         ix
       )
       when is_pid(server) do
    if {:gen, :call, 4} in stack,
      do: call_reply(e, caller, server, tag, request, ix, s),
      else: s
  end

  defp schedule(
         %{
           event:
             {parent, :send,
              {parent, ref, ref, [parent | _], {:erlang, :apply, [fun, []]}} = message, child}
         } = e,
         s,
         ix
       )
       when is_function(fun) and is_reference(ref) and is_pid(child),
       do: task(e, parent, child, message, ix, s)

  defp schedule(
         %{
           event:
             {parent, :call,
              {AshOnetime.Store.Postgres, :receive_committed_claim, [child, monitor, ref, _]}}
         } = e,
         s,
         ix
       ),
       do: committed_reply(e, parent, child, monitor, ref, ix, s)

  defp schedule(%{event: {parent, :getting_unlinked, child}} = e, s, ix),
    do: unlinked(e, parent, child, ix, s)

  defp schedule(
         %{event: {caller, :call, {:erts_internal, :flush_monitor_messages, [ref, false, true]}}} =
           e,
         s,
         ix
       ),
       do: flush(e, caller, ref, ix, s)

  defp schedule(
         %{event: {caller, :receive, {:DOWN, ref, :process, child, reason}}} = e,
         s,
         ix
       ),
       do: down(e, caller, ref, child, reason, ix, s)

  defp schedule(_e, s, _events), do: s

  # The receiver can admit a reply while the send BIF is still returning. Place
  # either native arrival just before the receive branch's demonitor. Moving a
  # receipt forward preserves its earlier source for the origin reducers.
  defp checkout_reply(sent, caller, pool, lock, request, ix, s) do
    [:reply_during_send, :reply_after_send] = Registry.scheduling(:checkout_reply, :request_reply)

    with %{} = returned <- send_return(ix, sent, caller, 2, request),
         %{
           event:
             {_, :return_from, _,
              {:ok, {:pool_ref, ^pool, queue, _, holder, ^lock}, _, checkin, _}}
         } = checkout <-
           following(ix, sent, caller, fn
             %{
               event:
                 {^caller, :return_from, {DBConnection.Holder, :checkout, 5},
                  {:ok, {:pool_ref, ^pool, _, _, _, ^lock}, _, _, _}}
             } ->
               true

             _ ->
               false
           end),
         [receipt] <-
           select(ix, {caller, :receive}, fn event ->
             event.event ===
               {caller, :receive, {:"ETS-TRANSFER", holder, pool, {lock, queue, checkin}}}
           end),
         %{} = demonitor <- demonitor_call(ix, returned, caller, lock),
         true <- sent.index < receipt.index and receipt.index < demonitor.index,
         true <- demonitor.index < checkout.index do
      before_demonitor(s, receipt, returned, demonitor)
    else
      _ -> s
    end
  end

  defp call_reply(sent, caller, server, tag, request, ix, s) do
    [:reply_during_send, :reply_after_send] = Registry.scheduling(:gen_call_reply, :request_reply)

    s = call_dispatch(s, sent, server, request, ix)

    with {ref, arity, value} <- gen_call_source(tag, request),
         %{child: ^server, source: monitor} <- monitor_reference(ix, caller, ref),
         true <- monitor.index < sent.index,
         %{} = returned <- send_return(ix, sent, caller, arity, value),
         %{} = demonitor <- demonitor_call(ix, returned, caller, ref),
         %{event: {_, :return_from, _, {:ok, reply}}} <-
           following(ix, demonitor, caller, fn
             %{event: {^caller, :return_from, {:gen, :call, 4}, _}} -> true
             _ -> false
           end),
         [receipt] <-
           select(ix, {caller, :receive}, &(&1.event === {caller, :receive, {tag, reply}})),
         true <- sent.index < receipt.index and receipt.index < demonitor.index do
      before_demonitor(s, receipt, returned, demonitor)
    else
      _ -> s
    end
  end

  # If the GenServer is in the capture, its next request can enter its mailbox
  # while the previous callback is finishing. Dispatch binds the exact envelope.
  defp call_dispatch(s, sent, server, request, ix) do
    with [receipt] <- select(ix, {server, :receive}, &(&1.event === {server, :receive, request})),
         true <- sent.index < receipt.index,
         [dispatch] <-
           select(ix, {server, :call}, fn
             %{event: {^server, :call, {:gen_server, :decode_msg, [_, _, _, _, _, ^request]}}} ->
               true

             _ ->
               false
           end),
         true <- receipt.index < dispatch.index do
      move(s, receipt, {:before, Capture.address(dispatch)})
    else
      _ -> s
    end
  end

  defp gen_call_source([:alias | ref], _request) when is_reference(ref), do: {ref, 3, :ok}
  defp gen_call_source(ref, request) when is_reference(ref), do: {ref, 2, request}
  defp gen_call_source(_tag, _request), do: nil

  defp send_return(ix, sent, caller, arity, value) do
    if {:erlang, :send, arity} in sent.stack do
      returned =
        following(ix, sent, caller, fn
          %{event: {^caller, :return_from, {:erlang, :send, ^arity}, _}} -> true
          _ -> false
        end)

      case returned do
        %{event: {_, _, _, ^value}} = returned -> returned
        _ -> nil
      end
    end
  end

  # The checkpoint program also validates the stack at this instruction. Check
  # it in its actual placement before projecting the stack after send returns.
  defp before_demonitor(s, receipt, %{stack: [{:erlang, :send, _} | stack]} = returned, demonitor) do
    expected = if receipt.index < returned.index, do: returned.stack, else: stack

    if receipt.stack === expected,
      do: move(s, %{receipt | stack: stack}, {:before, Capture.address(demonitor)}),
      else: s
  end

  defp before_demonitor(s, _receipt, _returned, _demonitor), do: s

  defp demonitor_call(ix, after_event, caller, ref) do
    following(ix, after_event, caller, fn
      %{event: {^caller, :call, {:erlang, :demonitor, [^ref, [:flush]]}}} -> true
      _ -> false
    end)
  end

  defp deferred(source, caller, f, ref, ix, s) do
    [:immediate_result, :reference_then_same_result] =
      Registry.scheduling(:deferred_port, :command_reply)

    call =
      previous(ix, source, caller, fn
        %{event: {^caller, :call, {:erts_internal, ^f, [port, _, _]}}} -> is_port(port)
        _ -> false
      end)

    with %{event: {_, _, {_, _, [port, _, _]}}} <- call,
         [received] <-
           select(ix, {caller, :receive}, fn
             %{event: {^caller, :receive, {^ref, _}}} -> true
             _ -> false
           end),
         {_, :receive, {^ref, result}} <- received.event,
         sent <-
           select(ix, {port, :send}, fn
             %{event: {^port, :send, {^ref, _}, ^caller}} -> true
             _ -> false
           end),
         true <-
           sent == [] or Enum.map(sent, & &1.event) == [{port, :send, {ref, result}, caller}],
         %{event: {_, _, _, ^result}} <-
           following(
             ix,
             source,
             caller,
             &match?(%{event: {^caller, :return_from, {:erlang, ^f, 3}, _}}, &1)
           ) do
      s = Enum.reduce(sent, s, &claim(&2, &1))

      s
      |> claim(received)
      |> put_in([:rewrites, Capture.address(source)], %{
        source
        | event: {caller, :return_from, {:erts_internal, f, 3}, result}
      })
    else
      _ -> failure(s, source, :deferred_port, :incomplete, :same_command_reply)
    end
  end

  defp inet(source, caller, port, ref, ix, s) do
    [:reply_before_return, :reply_at_return] = Registry.scheduling(:inet_reply, :command_reply)

    # The raw ledger already proved the exact send/4, monitor reference,
    # driver command and every byte copy. Rendering may replace those bytes
    # with stream spans; their native occurrence addresses remain unchanged.
    with [sent] <-
           select(ix, {port, :send}, fn
             %{event: {^port, :send, {:inet_reply, ^port, _, ^ref}, ^caller}} -> true
             _ -> false
           end),
         {_, :send, message, _} <- sent.event,
         [received] <- select(ix, {caller, :receive}, &(&1.event == {caller, :receive, message})),
         %{event: {_, _, _, status}} = returned <-
           following(
             ix,
             source,
             caller,
             &match?(%{event: {^caller, :return_from, {:prim_inet, :send, 4}, _}}, &1)
           ),
         {:inet_reply, ^port, ^status, ^ref} <- message,
         [write] <-
           Enum.filter(Map.get(s.write_groups, {port, ref}, []), fn write ->
             write.port === port and write.reference === ref and write.source.pid === caller and
               Enum.any?(write.copies, &(&1.index == source.index and &1.path == [2, 2, 1]))
           end),
         true <- source.index in write.indexes and returned.index in write.indexes,
         %{event: {^port, :receive, {^caller, {:command, _}}}} = command <-
           Map.get(ix.positions, write.command.index) do
      s
      |> move(received, {:before, Capture.address(returned)})
      |> move(sent, {:after, Capture.address(command)})
    else
      _ -> failure(s, source, :inet_reply, :incomplete, :same_port_monitor_and_status)
    end
  end

  defp async(source, caller, port, id, result, ix, s) do
    [:reply_before_recv0_return, :reply_at_recv0_return] =
      Registry.scheduling(:inet_async, :receive_command_reply)

    with [sent] <-
           select(
             ix,
             {port, :send},
             &(&1.event == {port, :send, {:inet_async, port, id, result}, caller})
           ),
         %{} = call <-
           previous(
             ix,
             source,
             caller,
             &match?(%{event: {^caller, :call, {:prim_inet, :async_recv, [^port, _, _]}}}, &1)
           ),
         %{} <-
           first(
             ix,
             {caller, :return_from},
             &match?(
               %{event: {^caller, :return_from, {:prim_inet, :async_recv, 3}, {:ok, ^id}}},
               &1
             )
           ),
         %{event: {_, _, _, ^result}} = anchor <-
           following(
             ix,
             call,
             caller,
             &match?(%{event: {^caller, :return_from, {:prim_inet, :recv0, 3}, _}}, &1)
           ) do
      s = move(s, source, {:before, Capture.address(anchor)})

      controls =
        select(ix, {port, :send}, fn
          %{event: {^port, :send, {^port, {:control, <<1, hi, lo>>}}, ^caller}} ->
            hi * 256 + lo == id

          _ ->
            false
        end)

      case controls do
        [control] -> move(s, control, {:before, Capture.address(sent)})
        [] -> s
        _ -> failure(s, source, :inet_async, :duplicate_control, :one_origin)
      end
    else
      _ -> s
    end
  end

  defp task(source, parent, child, {_, ref, _, _, _} = message, ix, s) do
    [:startup_after_spawned, :startup_at_spawned] =
      Registry.scheduling(:task_startup, :spawn_send_receive)

    with %{event: {^parent, :spawn, ^child, _}} <-
           first(ix, {parent, :spawn}, &match?(%{event: {^parent, :spawn, ^child, _}}, &1)),
         [received] <- select(ix, {child, :receive}, &(&1.event == {child, :receive, message})),
         %{event: {^child, :spawned, ^parent, _}} = spawned <-
           first(ix, {child, :spawned}, &match?(%{event: {^child, :spawned, ^parent, _}}, &1)) do
      s
      |> move(received, {:after, Capture.address(spawned)})
      |> task_reply(source, parent, child, ref, ix)
    else
      _ -> failure(s, source, :task_startup, :incomplete, :spawn_send_receive)
    end
  end

  defp task_reply(s, startup, parent, child, ref, ix) do
    [:reply_during_startup, :reply_before_join] = Registry.scheduling(:task_reply, :task_join)

    with %{child: ^child, source: monitor} <- monitor_reference(ix, parent, ref),
         true <- monitor.index < startup.index,
         %{} = demonitor <- demonitor_call(ix, startup, parent, ref),
         [%{event: {_, :send, message, _}} = sent] <-
           select(ix, {child, :send}, fn
             %{event: {^child, :send, {^ref, _}, ^ref}} -> true
             _ -> false
           end),
         [receipt] <- select(ix, {parent, :receive}, &(&1.event === {parent, :receive, message})),
         true <- startup.index < sent.index and sent.index < receipt.index,
         true <- receipt.index < demonitor.index do
      move(s, receipt, {:before, Capture.address(demonitor)})
    else
      _ -> s
    end
  end

  defp committed_reply(join, parent, child, monitor, ref, ix, s) do
    [:reply_before_join, :reply_during_join] =
      Registry.scheduling(:committed_worker_reply, :worker_join)

    with %{child: ^child, source: spawn} <- monitor_reference(ix, parent, monitor),
         true <- spawn.index < join.index,
         [%{event: {_, :send, {_, result} = message, _}} = sent] <-
           select(ix, {child, :send}, fn
             %{event: {^child, :send, {^ref, %AshOnetime.Store.Result{}}, ^parent}} -> true
             _ -> false
           end),
         [reply] <- select(ix, {parent, :receive}, &(&1.event === {parent, :receive, message})),
         down_event = {parent, :receive, {:DOWN, monitor, :process, child, :normal}},
         [down] <- select(ix, {parent, :receive}, &(&1.event === down_event)),
         %{event: {_, :return_from, _, ^result}} = returned <-
           following(ix, join, parent, fn
             %{
               event:
                 {^parent, :return_from, {AshOnetime.Store.Postgres, :receive_committed_claim, 4},
                  _}
             } ->
               true

             _ ->
               false
           end),
         true <- sent.index < reply.index and reply.index < down.index,
         true <- down.index < returned.index do
      # The worker may still be issuing SQL when the caller enters the join.
      # Keep the wire row and worker send ahead of both receipts in this view.
      s
      |> move(reply, {:before, Capture.address(returned)})
      |> move(down, {:before, Capture.address(returned)})
    else
      _ -> s
    end
  end

  defp unlinked(source, parent, child, ix, s) do
    [:unlink_before_flush, :unlink_at_flush] =
      Registry.scheduling(:task_unlink, :monitored_child_exit)

    with true <-
           any?(ix, child, fn
             %{event: {^child, :call, {:erlang, :unlink, [^parent]}}} -> true
             %{event: {^child, :exit, :normal}} -> true
             _ -> false
           end),
         %{ref: ref, source: monitor} <- monitor(ix, parent, child),
         %{} = demonitor <-
           following(
             ix,
             monitor,
             parent,
             &match?(%{event: {^parent, :call, {:erlang, :demonitor, [^ref, [:flush]]}}}, &1)
           ),
         %{} = anchor <-
           following(
             ix,
             demonitor,
             parent,
             &match?(%{event: {^parent, :return_from, {:erlang, :demonitor, 2}, true}}, &1)
           ) do
      move(s, source, {:after, Capture.address(anchor)})
    else
      _ -> s
    end
  end

  defp down(source, caller, ref, child, reason, ix, s) do
    [:received_and_flushed, :absent_and_flushed] =
      Registry.scheduling(:down_flush, :demonitor_flush)

    with %{child: ^child, source: origin} <- monitor_reference(ix, caller, ref),
         true <- origin.index < source.index,
         [^source] <- select(ix, {caller, :receive}, &(&1.event === source.event)),
         %{} = demonitor <- demonitor_call(ix, origin, caller, ref),
         %{} = returned <-
           following(
             ix,
             demonitor,
             caller,
             &match?(%{event: {^caller, :return_from, {:erlang, :demonitor, 2}, true}}, &1)
           ),
         true <- source.index < returned.index,
         true <- any?(ix, child, &match?(%{event: {^child, :exit, ^reason}}, &1)) do
      claim(s, source)
    else
      _ -> s
    end
  end

  defp flush(source, caller, ref, ix, s) do
    [:received_and_flushed, :absent_and_flushed] =
      Registry.scheduling(:down_flush, :demonitor_flush)

    with %{} = demonitor <-
           previous(
             ix,
             source,
             caller,
             &match?(%{event: {^caller, :call, {:erlang, :demonitor, [^ref, [:flush]]}}}, &1)
           ),
         %{source: origin} <- monitor_reference(ix, caller, ref),
         true <- origin.index < demonitor.index,
         %{event: {_, :return_from, _, true}} = returned <-
           following(
             ix,
             source,
             caller,
             &match?(
               %{event: {^caller, :return_from, {:erts_internal, :flush_monitor_messages, 3}, _}},
               &1
             )
           ) do
      s |> claim(source) |> claim(returned)
    else
      _ -> failure(s, source, :monitor_flush, :incomplete, :paired_monitor_flush_true)
    end
  end

  defp monitor(ix, parent, child) do
    Enum.find_value(owned(ix, parent), fn
      %{event: {^parent, :return_from, {:erlang, function, _}, {^child, ref}}} = e
      when function in [:spawn_opt, :spawn_monitor] and is_reference(ref) ->
        %{ref: ref, source: e}

      %{event: {^parent, :call, {:erlang, :monitor, [:process, ^child | _]}}} = e ->
        case following(
               ix,
               e,
               parent,
               &match?(%{event: {^parent, :return_from, {:erlang, :monitor, _}, _}}, &1)
             ) do
          %{event: {_, _, _, ref}} -> %{ref: ref, source: e}
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp monitor_reference(ix, parent, ref) do
    Enum.find_value(Map.get(ix.monitors, {parent, ref}, []), fn
      %{event: {^parent, :return_from, {:erlang, function, _}, {child, ^ref}}} = e
      when function in [:spawn_opt, :spawn_monitor] ->
        %{ref: ref, child: child, source: e}

      %{event: {^parent, :return_from, {:erlang, :monitor, arity}, ^ref}} = e
      when arity in [2, 3] ->
        case previous(ix, e, parent, &monitor_call?(&1, parent, arity)) do
          %{event: {_, :call, {_, _, [:process, child | _]}}} ->
            %{ref: ref, child: child, source: e}

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  defp monitor_call?(%{event: {parent, :call, {:erlang, :monitor, arguments}}}, parent, arity),
    do: length(arguments) == arity

  defp monitor_call?(_event, _parent, _arity), do: false

  # Every lookup names its events' owner, the first element of each event, and
  # a selection also their kind, the second. Each group keeps capture order,
  # which is index order, so a lookup returns what a scan of every event
  # returns, in the same order. Monitor results are grouped by owner and
  # reference.
  defp index(events) do
    monitors = for event <- events, key = monitor_key(event), key != nil, do: {key, event}

    owners =
      events
      |> Enum.group_by(&owner/1)
      |> Map.new(fn {key, group} -> {key, List.to_tuple(group)} end)

    %{
      owners: owners,
      kinds: Enum.group_by(events, &kind/1),
      monitors: Enum.group_by(monitors, &elem(&1, 0), &elem(&1, 1)),
      positions: Enum.reduce(events, %{}, &Map.put_new(&2, &1.index, &1))
    }
  end

  defp owner(%{event: event}) when is_tuple(event) and tuple_size(event) >= 2,
    do: elem(event, 0)

  defp owner(_event), do: :none

  defp kind(%{event: event}) when is_tuple(event) and tuple_size(event) >= 2,
    do: {elem(event, 0), elem(event, 1)}

  defp kind(_event), do: :none

  defp monitor_key(%{event: {parent, :return_from, {:erlang, function, _}, {_child, ref}}})
       when function in [:spawn_opt, :spawn_monitor],
       do: {parent, ref}

  defp monitor_key(%{event: {parent, :return_from, {:erlang, :monitor, _}, ref}}),
    do: {parent, ref}

  defp monitor_key(_event), do: nil

  defp owned(ix, owner), do: ix.owners |> Map.get(owner, {}) |> Tuple.to_list()
  defp select(ix, kind, predicate), do: ix.kinds |> Map.get(kind, []) |> Enum.filter(predicate)
  defp first(ix, kind, predicate), do: ix.kinds |> Map.get(kind, []) |> Enum.find(predicate)
  defp any?(ix, owner, predicate), do: ix |> owned(owner) |> Enum.any?(predicate)

  defp previous(ix, source, owner, predicate) do
    group = Map.get(ix.owners, owner, {})
    backward(group, beyond(group, source.index - 1, 0, tuple_size(group)) - 1, predicate)
  end

  defp following(ix, source, owner, predicate) do
    group = Map.get(ix.owners, owner, {})
    forward(group, beyond(group, source.index, 0, tuple_size(group)), predicate)
  end

  # The first position whose event index exceeds `index`.
  defp beyond(_group, _index, low, low), do: low

  defp beyond(group, index, low, high) do
    middle = div(low + high, 2)

    if elem(group, middle).index > index,
      do: beyond(group, index, low, middle),
      else: beyond(group, index, middle + 1, high)
  end

  defp backward(_group, position, _predicate) when position < 0, do: nil

  defp backward(group, position, predicate) do
    event = elem(group, position)
    if predicate.(event), do: event, else: backward(group, position - 1, predicate)
  end

  defp forward(group, position, _predicate) when position >= tuple_size(group), do: nil

  defp forward(group, position, predicate) do
    event = elem(group, position)
    if predicate.(event), do: event, else: forward(group, position + 1, predicate)
  end

  defp claim(s, e), do: %{s | claimed: MapSet.put(s.claimed, Capture.address(e))}
  defp move(s, e, anchor), do: %{s | moves: Map.update(s.moves, anchor, [e], &(&1 ++ [e]))}

  defp failure(s, e, rule, actual, expected),
    do: %{
      s
      | errors: [
          %{
            index: e.index,
            at: Map.take(e, [:mfa, :role, :stack]),
            rule: rule,
            actual: actual,
            expected: expected
          }
          | s.errors
        ]
    }
end
