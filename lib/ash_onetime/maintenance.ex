# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Maintenance do
  @moduledoc "Runs and reads maintenance for a declared AshOnetime installation."

  require Logger

  alias AshOnetime.{Error, Install}
  alias AshOnetime.Maintenance.{Deadline, Report, Status}
  alias AshOnetime.Store.{Postgres, Result}

  @steps [:roll, :cleanup, :reap, :prune]

  @doc """
  Runs the selected schemas and steps in roll, cleanup, reap, prune order.

  Each step commits independently. A step reports `:skipped` when another transaction
  holds its advisory key. The optional `:timeout` overrides the install's `run_timeout_ms`
  for each schema's full pass. A report is returned even if validation or a step fails.
  """
  @spec run(module(), keyword()) :: {:ok, Report.t()} | {:error, Report.t()}
  def run(install, options \\ []) do
    started = DateTime.utc_now()

    with :ok <- validate_options(options, [:prefixes, :steps, :timeout]),
         {:ok, repo} <- Install.repo(install),
         settings = Install.settings(install),
         {:ok, budget} <- Deadline.budget(options, settings.run_timeout_ms),
         :ok <- outside_transaction(repo),
         {:ok, prefixes} <- Install.prefixes(install),
         {:ok, selected} <- selection(prefixes, options[:prefixes], :prefixes),
         {:ok, steps} <- selection(@steps, options[:steps], :steps) do
      schemas =
        Enum.map(selected, fn prefix ->
          deadline = Deadline.start(budget)
          target = Postgres.for_repo(repo, prefix, install: install)

          %{
            prefix: prefix,
            steps: Enum.map(steps, &step(install, target, &1, settings, deadline))
          }
        end)

      report = report(install, started, schemas)
      if Enum.any?(schemas, &failed?/1), do: {:error, report}, else: {:ok, report}
    else
      {:error, %Error{} = error} -> {:error, %{report(install, started, []) | error: error}}
    end
  end

  @doc """
  Reads the current database verdict for every schema of the install.

  The optional `:timeout` overrides the install's `status_timeout_ms` for each schema.
  """
  @spec status(module(), keyword()) :: {:ok, Status.t()} | {:error, Error.t()}
  def status(install, options \\ []) do
    with :ok <- validate_options(options, [:timeout]),
         {:ok, repo} <- Install.repo(install),
         {:ok, budget} <- Deadline.budget(options, Install.settings(install).status_timeout_ms),
         :ok <- outside_transaction(repo),
         {:ok, prefixes} <- Install.prefixes(install),
         {:ok, maintainer, readers} <- Install.roles(install),
         {:ok, status} <- read_status(install, repo, prefixes, budget, {maintainer, readers}) do
      {:ok, status}
    end
  end

  @doc "Returns true when every schema is ready."
  @spec ready?(module(), keyword()) :: boolean()
  def ready?(install, options \\ []),
    do: match?({:ok, %Status{ready?: true}}, status(install, options))

  @doc false
  def read_status(install, repo, prefixes, budget, roles) do
    settings = Install.settings(install)

    schemas =
      Enum.map(prefixes, fn prefix ->
        deadline = Deadline.start(budget)
        target = Postgres.for_repo(repo, prefix, install: install)
        started = System.monotonic_time(:millisecond)

        case Postgres.maintenance_status(target, deadline, settings.reap_after, roles) do
          {:ok, facts} ->
            Status.schema(prefix, facts, settings, started)

          %Result{reason: reason} ->
            Status.invalid_schema(prefix, %{}, %{}, started, settings, [reason])
        end
      end)

    status = %Status{
      ready?: Enum.all?(schemas, & &1.ready?),
      refused?: Enum.any?(schemas, & &1.refused?),
      reasons: schemas |> Enum.flat_map(& &1.reasons) |> Enum.uniq(),
      schemas: schemas
    }

    :telemetry.execute([:ash_onetime, :maintenance, :status], %{schemas: length(schemas)}, %{
      install: install,
      ready?: status.ready?,
      refused?: status.refused?,
      reasons: status.reasons
    })

    if not status.ready? do
      Logger.warning("AshOnetime maintenance is not ready",
        install: install,
        reasons: status.reasons
      )
    end

    {:ok, status}
  end

  defp step(install, target, step, settings, deadline) do
    started = System.monotonic_time()

    {outcome, counts, refusals} =
      case Postgres.maintenance_step(target, step, settings, deadline) do
        {:ok, counts, refusals} -> {:ok, counts, refusals}
        :skipped -> {:skipped, %{}, %{}}
        %Result{} = result -> {{:error, result_error(result)}, %{}, %{}}
      end

    duration = System.monotonic_time() - started
    prefix = target.prefix
    meta = %{install: install, prefix: prefix, step: step, outcome: outcome}
    measurements = Map.put(counts, :duration, duration)
    :telemetry.execute([:ash_onetime, :maintenance, :step], measurements, meta)

    if match?({:error, _}, outcome) or permanent?(refusals) do
      Logger.warning("AshOnetime maintenance step did not succeed",
        install: install,
        prefix: prefix,
        step: step
      )
    end

    %{step: step, outcome: outcome, counts: counts, refusals: refusals, duration: duration}
  end

  defp outside_transaction(repo) do
    if repo.in_transaction?(),
      do: {:error, Error.new(:in_transaction, "maintenance requires its own transaction")},
      else: :ok
  end

  defp validate_options(options, allowed) do
    if Keyword.keyword?(options) and Keyword.keys(options) -- allowed == [] and
         Enum.uniq(Keyword.keys(options)) == Keyword.keys(options),
       do: :ok,
       else: {:error, Error.new(:invalid_option, "maintenance options are invalid")}
  end

  defp selection(all, nil, _field), do: {:ok, all}

  defp selection(all, selected, field) do
    if is_list(selected) and selected -- all == [],
      do: {:ok, Enum.filter(all, &(&1 in selected))},
      else:
        {:error, Error.new(:invalid_option, "maintenance selection is invalid", %{option: field})}
  end

  defp report(install, started, schemas) do
    %Report{
      install: install,
      started_at: started,
      finished_at: DateTime.utc_now(),
      schemas: schemas
    }
  end

  defp failed?(schema),
    do: Enum.any?(schema.steps, &(match?({:error, _}, &1.outcome) or permanent?(&1.refusals)))

  defp permanent?(refusals), do: Map.keys(refusals) -- [:lock_unavailable] != []

  defp result_error(%Result{error: %Error{} = error}), do: error

  defp result_error(%Result{reason: reason}),
    do: Error.new(reason, "maintenance database call failed")
end
