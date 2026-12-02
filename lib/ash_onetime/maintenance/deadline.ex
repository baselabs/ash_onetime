# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Maintenance.Deadline do
  @moduledoc false

  alias AshOnetime.Error
  alias AshOnetime.Store.Result

  @headroom 5_000
  @maximum 2_147_483_647

  def new(options) do
    default = Application.get_env(:ash_onetime, :maintenance_statement_timeout_ms, 60_000)

    with true <- Keyword.keyword?(options),
         timeout <- Keyword.get(options, :timeout, default),
         true <- is_integer(timeout) and timeout > @headroom and timeout <= @maximum do
      {:ok, System.monotonic_time(:millisecond) + timeout}
    else
      _ ->
        {:error, Error.new(:invalid_request, "maintenance timeout must leave a positive server bound")}
    end
  end

  def remaining(deadline) do
    available = deadline - System.monotonic_time(:millisecond)

    if available > @headroom,
      do: {:ok, available, available - @headroom},
      else: {:error, Result.failure(:maintenance_timeout, :not_started, :not_applicable)}
  end
end
