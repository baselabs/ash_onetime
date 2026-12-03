# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.Derivations do
  @moduledoc false
  alias AshOnetime.Test.ExitBoundary.{Comparator, Faults, References, Registry}

  @contract {AshOnetime.Response, :contract, 4}

  # A reference capture runs its root in a fresh process whose only planted
  # state is the fault. Its events then depend on the root, its arguments, the
  # fault, and code and configuration that stay fixed for one comparison. This
  # side's build reuses the reference of an identical input. Binding.capture/4
  # draws a random cursor salt when a context callback is declared, so it is
  # captured on every call.
  @fresh [{AshOnetime.Recovery.Binding, :capture, 4}]

  # The side's captures share one trace session, which this build destroys
  # however it ends.
  def build(indexed, side) do
    initial = %{active: %{}, slots: %{}, sources: prior_sources(side), errors: []}
    session = if Enum.any?(indexed.events, &capturing_root?/1), do: References.open_session()
    memo = %{references: %{}, inputs: MapSet.new(), session: session}

    try do
      {state, memo} =
        Enum.reduce(indexed.events, {initial, memo}, fn e, {state, memo} ->
          event(e, state, side, memo)
        end)

      Comparator.counted(:derivation_captures_distinct, MapSet.size(memo.inputs))
      state
    after
      if session, do: References.close_session(session)
    end
  end

  defp capturing_root?(%{event: {_pid, :call, {m, f, args}}}) do
    root = {m, f, length(args)}
    root != @contract and root in Registry.derivations()
  end

  defp capturing_root?(_event), do: false

  defp prior_sources(side) do
    case Map.get(side, :prior_derivations) do
      nil ->
        %{}

      prior ->
        prior.sources
        |> Enum.group_by(fn {{root, _}, _} -> root end)
        |> Map.new(&last_source/1)
    end
  end

  defp last_source({root, sources}) do
    {_, value} = Enum.max_by(sources, fn {{_, n}, _} -> n end)
    {{root, -1}, value}
  end

  defp event(%{event: {pid, :call, {m, f, args}}} = e, state, side, memo) do
    root = {m, f, length(args)}

    if root in Registry.derivations() and not Map.has_key?(state.active, pid) do
      {reference, memo} = reference(root, args, side, memo)
      frame = %{root: root, reference: reference, position: 0, input: args, index: e.index}
      state = put_in(state.active[pid], frame)
      # Source inputs remain in the paired comparison.
      {advance(e, state, false), memo}
    else
      {interior(e, state), memo}
    end
  end

  defp event(e, state, _side, memo), do: {event(e, state), memo}

  defp event(%{event: {pid, :return_from, root, _value}} = e, state) do
    case Map.get(state.active, pid) do
      %{root: ^root, reference: reference, position: position} = frame ->
        state = advance(e, state, true)

        state =
          if position + 1 == tuple_size(reference),
            do: state,
            else: fail(state, e, :derived_sequence_length, position + 1, tuple_size(reference))

        %{
          state
          | active: Map.delete(state.active, pid),
            sources: Map.put(state.sources, {root, frame.index}, elem(e.event, 3))
        }

      nil ->
        state

      _ ->
        interior(e, state)
    end
  end

  defp event(e, state), do: interior(e, state)

  defp reference(@contract, _args, side, memo),
    do: {List.to_tuple(side.contract_reference.events), memo}

  defp reference(root, args, side, memo) do
    input = {root, args, side.row.fault}
    memo = %{memo | inputs: MapSet.put(memo.inputs, input)}

    case Map.fetch(memo.references, input) do
      {:ok, reference} when root not in @fresh ->
        Comparator.counted(:derivation_memo_hits, 1)
        {reference, memo}

      _missing ->
        reference = root |> capture(args, side, memo.session) |> List.to_tuple()

        references =
          if root in @fresh,
            do: memo.references,
            else: Map.put(memo.references, input, reference)

        {reference, %{memo | references: references}}
    end
  end

  # The setup closure holds only the fault. A closure over `side` would copy the
  # side's whole trace into every capture's fresh root process.
  defp capture(root, args, side, session) do
    fault = side.row.fault
    setup = fn -> Faults.put(fault) end
    invoke = fn -> apply(elem(root, 0), elem(root, 1), args) end
    Comparator.counted(:derivation_captures, 1)

    events =
      Comparator.timed(:derivation_capture, fn ->
        References.capture(invoke, root, setup, session)
      end)

    References.index(events)
  end

  defp interior(e, state) do
    case Map.get(state.active, e.pid) do
      nil -> state
      frame -> if frame.root in e.stack, do: advance(e, state, true), else: state
    end
  end

  defp advance(e, state, project?) do
    frame = state.active[e.pid]
    payload = Tuple.delete_at(e.event, 0)

    expected =
      case reference_at(frame.reference, frame.position) do
        {_key, _ordinal, expected} -> expected
        nil -> :undeclared_derived_event
      end

    state =
      if payload === expected,
        do: state,
        else: fail(state, e, :derived_expression, payload, expected)

    state =
      if project? and payload === expected,
        do: put_in(state.slots[e.index], {:derived, frame.root, frame.position}),
        else: state

    put_in(state.active[e.pid], %{frame | position: frame.position + 1})
  end

  defp reference_at(reference, position) when position < tuple_size(reference),
    do: elem(reference, position)

  defp reference_at(_reference, _position), do: nil

  defp fail(state, e, rule, actual, expected),
    do: %{
      state
      | errors: [
          %{
            at: Map.take(e, [:mfa, :role, :stack]),
            index: e.index,
            rule: rule,
            actual: actual,
            expected: expected
          }
          | state.errors
        ]
    }
end
