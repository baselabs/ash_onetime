# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Mix.Maintenance do
  @moduledoc false

  alias AshOnetime.Install

  # The install module is compiled before the task runs, so its name is an existing atom.
  def install!(name) when is_binary(name) do
    install = Module.safe_concat([name])
    if Install.declared?(install), do: install, else: Mix.raise("install is not available")
  rescue
    ArgumentError -> Mix.raise("install is not available")
  end

  def install!(_name), do: Mix.raise("--install is required")

  def ensure_repo_started(repo) do
    Mix.Task.run("app.config")

    with {:ok, _apps} <- Application.ensure_all_started(:ecto_sql),
         {:ok, _apps} <- Application.ensure_all_started(:postgrex) do
      case repo.start_link() do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, _reason} -> startup_error()
      end
    else
      {:error, _reason} -> startup_error()
    end
  rescue
    _exception -> startup_error()
  catch
    :exit, _reason -> startup_error()
  end

  defp startup_error, do: {:error, "repo failed to start (see application logs)"}
end
