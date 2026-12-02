# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Maintain do
  @shortdoc "Runs the declared ash_onetime maintenance pass"
  @moduledoc """
  Runs the maintenance pass for an installation.

  See [Operations](../../../documentation/topics/operations/operations.md#install-and-schedule-maintenance).

      mix ash_onetime.maintain --install MyApp.Onetime

  `--timeout` sets the run budget per schema in milliseconds.
  """

  use Mix.Task

  alias AshOnetime.{Install, Maintenance}
  alias AshOnetime.Mix.Maintenance, as: TaskSupport

  @impl Mix.Task
  def run(arguments) do
    Mix.Task.run("compile")

    {options, positional, invalid} =
      OptionParser.parse(arguments, strict: [install: :string, timeout: :integer])

    if positional != [] or invalid != [], do: Mix.raise("invalid ash_onetime maintain arguments")

    install = TaskSupport.install!(options[:install])

    with {:ok, repo} <- Install.repo(install),
         :ok <- TaskSupport.ensure_repo_started(repo),
         {:ok, report} <- Maintenance.run(install, Keyword.take(options, [:timeout])) do
      print(report)
      :ok
    else
      {:error, %Maintenance.Report{} = report} ->
        print(report)
        Mix.raise("ash_onetime maintenance failed")

      {:error, reason} ->
        Mix.raise("ash_onetime maintenance could not start: #{inspect(reason)}")
    end
  end

  defp print(report) do
    if report.error, do: Mix.shell().error(inspect(report.error.code))

    for schema <- report.schemas, step <- schema.steps do
      outcome =
        case step.outcome do
          {:error, error} -> error.code
          outcome -> outcome
        end

      Mix.shell().info(
        "#{schema.prefix} #{step.step} #{outcome} #{inspect(step.counts)} #{inspect(step.refusals)}"
      )
    end
  end
end
