# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Maintenance.Deadline do
  @moduledoc false

  alias AshOnetime.Error
  alias AshOnetime.Store.Result

  @headroom 5_000
  @maximum 2_147_483_647
  @default_budget 65_000

  def new(options) do
    with {:ok, budget} <- budget(options, @default_budget) do
      {:ok, start(budget)}
    end
  end

  def budget(options, default) do
    with {:ok, cap} <- statement_cap(),
         true <- Keyword.keyword?(options),
         timeout <- Keyword.get(options, :timeout, default),
         true <- valid_budget?(timeout) do
      {:ok, {timeout, cap}}
    else
      {:error, %Error{}} = error -> error
      false -> invalid_budget()
    end
  end

  def start({timeout, cap}), do: {System.monotonic_time(:millisecond) + timeout, cap}

  # rule:maintenance-budget-floor
  def valid_budget?(timeout),
    do: is_integer(timeout) and timeout > @headroom and timeout <= @maximum

  def statement_cap do
    cap = Application.get_env(:ash_onetime, :maintenance_statement_timeout_ms, 60_000)

    if is_integer(cap) and cap in 1..@maximum do
      {:ok, cap}
    else
      {:error,
       Error.new(:invalid_request, "maintenance_statement_timeout_ms must be in 1..2147483647")}
    end
  end

  def store(:infinity), do: {:ok, {:infinity, @maximum}}

  def store(timeout) when is_integer(timeout) and timeout > @headroom,
    do: {:ok, start({timeout, @maximum})}

  def store(_timeout),
    do: {:error, Result.failure(:invalid_request, :not_started, :not_applicable)}

  def time_left({:infinity, _cap}), do: :infinity

  def time_left({deadline, _cap}), do: deadline - System.monotonic_time(:millisecond)

  def remaining({:infinity, cap}), do: {:ok, :infinity, cap}

  def remaining({_deadline, cap} = deadline) do
    available = time_left(deadline)

    if available > @headroom,
      do: {:ok, available, min(available - @headroom, cap)},
      else: {:error, Result.failure(:maintenance_timeout, :not_started, :not_applicable)}
  end

  defp invalid_budget do
    {:error,
     Error.new(:invalid_request, "maintenance timeout must leave a positive server bound")}
  end
end
