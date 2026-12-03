# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.PairIndex do
  @moduledoc false

  # The native call/return pairs of one capture, grouped once by process, by
  # process and MFA, and by MFA. Each group is in call order. A lookup returns
  # exactly the pairs that a scan of every pair with the same bounds selects,
  # in call order. A return always follows its own call, so a return before an
  # index also places the call before it.
  def build(pairs) do
    ordered = pairs |> Map.values() |> Enum.sort_by(& &1.source.index)

    %{
      processes: grouped(ordered, & &1.source.pid),
      calls: grouped(ordered, &{&1.source.pid, &1.source.mfa}),
      functions: grouped(ordered, & &1.source.mfa)
    }
  end

  # Every pair of one MFA, in any process.
  def function(index, mfa), do: index.functions |> Map.get(mfa, {}) |> Tuple.to_list()

  # The pairs of a process, or of one MFA in it (`mfa` :any takes every MFA),
  # whose call follows `first` and whose return precedes `last`. A nil `first`
  # leaves the interval open at its start.
  def within(index, pid, mfa, first, last) do
    group = group(index, pid, mfa)
    take(group, start(group, first), last, &(&1.returned.index < last), [])
  end

  # The pairs whose call lies strictly between `first` and `last`.
  def started(index, pid, mfa, first, last) do
    group = group(index, pid, mfa)
    take(group, start(group, first), last, fn _pair -> true end, [])
  end

  # The pairs whose call follows `first`.
  def following(index, pid, mfa, first) do
    group = group(index, pid, mfa)
    group |> Tuple.to_list() |> Enum.drop(start(group, first))
  end

  # The pairs whose call precedes `at` and whose return follows it.
  def enclosing(index, pid, mfa, at),
    do: take(group(index, pid, mfa), 0, at, &(&1.returned.index > at), [])

  defp grouped(ordered, key) do
    ordered
    |> Enum.group_by(key)
    |> Map.new(fn {value, pairs} -> {value, List.to_tuple(pairs)} end)
  end

  defp group(index, pid, :any), do: Map.get(index.processes, pid, {})
  defp group(index, pid, mfa), do: Map.get(index.calls, {pid, mfa}, {})

  defp start(_group, nil), do: 0
  defp start(group, first), do: search(group, first, 0, tuple_size(group))

  # The first position whose call index exceeds `first`.
  defp search(_group, _first, low, low), do: low

  defp search(group, first, low, high) do
    middle = div(low + high, 2)

    if elem(group, middle).source.index > first,
      do: search(group, first, low, middle),
      else: search(group, first, middle + 1, high)
  end

  defp take(group, position, last, keep?, kept) when position < tuple_size(group) do
    pair = elem(group, position)

    cond do
      pair.source.index >= last -> Enum.reverse(kept)
      keep?.(pair) -> take(group, position + 1, last, keep?, [pair | kept])
      true -> take(group, position + 1, last, keep?, kept)
    end
  end

  defp take(_group, _position, _last, _keep?, kept), do: Enum.reverse(kept)
end
