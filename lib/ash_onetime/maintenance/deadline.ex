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
    with {:ok, cap} <- statement_cap(),
         true <- Keyword.keyword?(options),
         timeout <- Keyword.get(options, :timeout, @default_budget),
         true <- is_integer(timeout) and timeout > @headroom and timeout <= @maximum do
      {:ok, {System.monotonic_time(:millisecond) + timeout, cap}}
    else
      {:error, %Error{}} = error -> error
      false -> invalid_budget()
    end
  end

  def statement_cap do
    cap = Application.get_env(:ash_onetime, :maintenance_statement_timeout_ms, 60_000)

    if is_integer(cap) and cap in 1..@maximum do
      {:ok, cap}
    else
      {:error,
       Error.new(:invalid_request, "maintenance_statement_timeout_ms must be in 1..2147483647")}
    end
  end

  def remaining({deadline, cap}) do
    available = deadline - System.monotonic_time(:millisecond)

    if available > @headroom,
      do: {:ok, available, min(available - @headroom, cap)},
      else: {:error, Result.failure(:maintenance_timeout, :not_started, :not_applicable)}
  end

  defp invalid_budget do
    {:error, Error.new(:invalid_request, "maintenance timeout must leave a positive server bound")}
  end
end
