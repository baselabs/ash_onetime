# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Maintenance.Status do
  @moduledoc "Reports an installation's database-backed maintenance readiness."

  @enforce_keys [:ready?, :refused?, :reasons, :schemas]
  defstruct [:ready?, :refused?, :reasons, :schemas]

  @retention_event [:ash_onetime, :maintenance, :retention]

  @type t :: %__MODULE__{
          ready?: boolean(),
          refused?: boolean(),
          reasons: [atom()],
          schemas: [map()]
        }

  @doc false
  def schema(prefix, %{"observed_at" => observed, "checks" => checks} = facts, settings, started) do
    with true <- is_binary(observed) and is_map(checks),
         {:ok, now, _offset} <- DateTime.from_iso8601(observed),
         {:ok, overdue?, refused?, deadlines} <- step_ages(facts["steps"], now, settings),
         coverage when is_binary(coverage) <- facts["coverage_until"],
         {:ok, coverage} <- Date.from_iso8601(coverage) do
      date = DateTime.to_date(now)
      admission_floor = Date.shift(date, month: 1)

      projected = DateTime.add(now, settings.overdue_after)
      floor = projected |> DateTime.to_date() |> Date.shift(month: 1)
      raised_floor = Date.shift(date, month: settings.minimum_window)
      ready_floor = if Date.compare(floor, raised_floor) == :lt, do: raised_floor, else: floor

      reasons =
        contract_reasons(checks) ++
          reason(overdue?, :step_overdue) ++
          reason(refused?, :maintenance_overdue) ++
          reason(Date.compare(coverage, ready_floor) == :lt, :partition_coverage) ++
          reason(facts["default_has_rows"] == true, :default_has_rows) ++
          reason(
            old?(facts["oldest_cleanup_age_seconds"], settings.overdue_after),
            :cleanup_backlog
          ) ++
          reason(
            old?(facts["oldest_reap_eligible_age_seconds"], settings.overdue_after),
            :reap_backlog
          )

      deadlines =
        deadlines ++
          calendar_deadlines(now, projected) ++
          age_deadline(facts["oldest_cleanup_age_seconds"], settings.overdue_after) ++
          age_deadline(facts["oldest_reap_eligible_age_seconds"], settings.overdue_after)

      %{
        prefix: prefix,
        ready?: reasons == [],
        refused?: refused? or Date.compare(coverage, admission_floor) == :lt,
        reasons: reasons,
        facts: facts,
        expires_at: started + Enum.min(deadlines, fn -> refresh_interval(settings) end)
      }
    else
      _ ->
        invalid_schema(
          prefix,
          if(is_map(checks), do: checks, else: %{}),
          facts,
          started,
          settings
        )
    end
  end

  def schema(prefix, facts, settings, started) do
    invalid_schema(prefix, %{}, facts, started, settings)
  end

  @doc false
  def refresh_interval(settings), do: min(settings.overdue_after * 250, 300_000)

  defp step_ages(steps, now, settings) when is_map(steps) do
    Enum.reduce_while(~w(roll cleanup reap prune), {:ok, false, false, []}, fn
      step, {:ok, overdue?, refused?, deadlines} ->
        row = steps[step] || %{}

        case DateTime.from_iso8601(row["last_success_at"] || row["installed_at"] || "") do
          {:ok, last, _offset} ->
            age = max(DateTime.diff(now, last, :millisecond), 0)
            overdue = settings.overdue_after * 1_000 - age
            refuse = settings.refuse_after * 1_000 - age
            future = Enum.filter([overdue, refuse], &(&1 > 0))
            {:cont, {:ok, overdue? or overdue <= 0, refused? or refuse <= 0, deadlines ++ future}}

          _ ->
            {:halt, :error}
        end
    end)
  end

  defp step_ages(_steps, _now, _settings), do: :error

  defp calendar_deadlines(now, projected) do
    Enum.map([now, projected], fn instant ->
      next_day = instant |> DateTime.to_date() |> Date.add(1) |> DateTime.new!(~T[00:00:00])
      max(DateTime.diff(next_day, instant, :millisecond), 1)
    end)
  end

  @doc false
  def invalid_schema(prefix, checks, facts, started, settings, read_reasons \\ []) do
    %{
      prefix: prefix,
      ready?: false,
      refused?: true,
      reasons: [:maintenance_unverified | read_reasons ++ contract_reasons(checks, true)],
      facts: facts,
      expires_at: started + refresh_interval(settings)
    }
  end

  @doc false
  def emit_retention(install, %{prefix: prefix, facts: facts, reasons: reasons}) do
    metadata = %{install: install, prefix: prefix}

    with false <- :maintenance_unverified in reasons,
         %{
           "checks" =>
             %{
               "policy" => true,
               "acl" => true,
               "trust" => true,
               "definers" => true,
               "prune" => true
             } = checks,
           "partition_horizon_days" => days,
           "default_rows" => %{"count" => count, "capped" => capped},
           "cleanup_backlog" => %{"idempotency" => idempotency, "nonce" => nonce}
         }
         when is_integer(days) and is_integer(count) and is_boolean(capped) <- facts,
         true <- Enum.all?(checks, fn {_name, passed?} -> passed? == true end),
         {:ok, idempotency} <- store_measurements(idempotency),
         {:ok, nonce} <- store_measurements(nonce) do
      :telemetry.execute(
        @retention_event,
        %{
          available: 1,
          partition_horizon_days: days,
          default_rows: count,
          default_rows_capped: flag(capped)
        },
        metadata
      )

      Enum.each([idempotency: idempotency, nonce: nonce], fn {store, measurements} ->
        :telemetry.execute(
          @retention_event ++ [:store],
          measurements,
          Map.put(metadata, :store, store)
        )
      end)
    else
      _ -> emit_retention_unavailable(install, prefix)
    end
  end

  @doc false
  def emit_retention_unavailable(install, prefix) do
    :telemetry.execute(@retention_event, %{available: 0}, %{install: install, prefix: prefix})
  end

  defp store_measurements(%{"count" => count, "capped" => capped, "oldest_age_seconds" => age})
       when is_integer(count) and is_boolean(capped) and
              (is_integer(age) or (count == 0 and is_nil(age))) do
    {:ok, %{eligible: count, eligible_capped: flag(capped), oldest_overdue_seconds: age || 0}}
  end

  defp store_measurements(_store), do: :error

  defp flag(true), do: 1
  defp flag(false), do: 0

  defp contract_reasons(checks, default \\ false) do
    for {key, code} <- [
          {"policy", :maintenance_blinded},
          {"acl", :maintenance_not_permitted},
          {"trust", :untrusted_dependency},
          {"definers", :maintenance_definition},
          {"prune", :prune_blocked}
        ],
        Map.get(checks, key, default) != true,
        do: code
  end

  defp old?(age, threshold), do: is_integer(age) and age >= threshold
  defp reason(true, code), do: [code]
  defp reason(false, _code), do: []

  defp age_deadline(age, threshold) when is_integer(age) and age < threshold,
    do: [max((threshold - age - 1) * 1_000, 1)]

  defp age_deadline(_age, _threshold), do: []
end
