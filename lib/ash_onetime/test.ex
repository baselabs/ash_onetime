# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test do
  @moduledoc "Checks production maintenance declarations from a consumer test."

  alias AshOnetime.Install

  @doc "Raises when a declaration or its production Oban configuration cannot schedule maintenance."
  def assert_maintenance_configured(install, oban_config) do
    with true <- Install.declared?(install),
         :ok <- verify_runner(install, oban_config) do
      :ok
    else
      false -> raise ArgumentError, "expected an AshOnetime.Install declaration"
      {:error, error} -> raise ArgumentError, error.message
    end
  end

  defp verify_runner(install, oban_config) do
    case Install.settings(install) do
      %{runner: :external} -> :ok
      %{runner: :oban} -> AshOnetime.Oban.verify(install, oban_config)
    end
  end
end
