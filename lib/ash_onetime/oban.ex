# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Oban do
  @moduledoc "Configures and checks Oban scheduling for maintenance installs."

  alias AshOnetime.{Error, Install}
  alias AshOnetime.Oban.MaintenanceWorker

  @queue :ash_onetime_maintenance
  @cron_plugins [Oban.Plugins.Cron, Oban.Cron]

  @doc "Merges the maintenance queue and install schedules into a scheduling node's Oban configuration."
  def config(installs, config) do
    entries =
      installs
      |> Enum.uniq()
      |> Enum.filter(&(Install.settings(&1).runner == :oban))
      |> Enum.map(&entry/1)

    case entries do
      [] ->
        config

      _ ->
        queues = Keyword.get(config, :queues) || []
        config = Keyword.put(config, :queues, Keyword.put_new(queues, @queue, 1))
        put_cron(config, entries)
    end
  end

  @doc false
  def cron(seconds) when rem(seconds, 60) == 0 do
    minutes = div(seconds, 60)

    cond do
      minutes in 1..59 and rem(60, minutes) == 0 ->
        "*/#{minutes} * * * *"

      minutes in 60..1_439 and rem(minutes, 60) == 0 and rem(1_440, minutes) == 0 ->
        "0 */#{div(minutes, 60)} * * *"

      minutes == 1_440 ->
        "0 0 * * *"

      true ->
        nil
    end
  end

  def cron(_seconds), do: nil

  # Oban is optional: choose the checks at compile time, as the maintenance worker does.
  if Code.ensure_loaded?(Oban) do
    alias Oban.Config

    @doc false
    def verify_running(install, instance) do
      verify(install, Oban.config(instance))
    rescue
      _exception -> invalid("the install's Oban instance must start before the install")
    end

    @doc false
    def verify(install, config) when is_list(config) do
      case Config.validate(config) do
        :ok -> verify(install, Config.new(config))
        {:error, _message} -> invalid("Oban configuration is invalid")
      end
    end
  else
    @doc false
    def verify_running(_install, _instance), do: invalid("the Oban runner requires Oban")

    @doc false
    def verify(_install, config) when is_list(config),
      do: invalid("the Oban runner requires Oban")
  end

  def verify(_install, %{testing: mode}) when mode in [:inline, :manual], do: :ok

  def verify(install, %{peer: peer, plugins: plugins}) do
    case {can_lead?(peer), scheduled?(plugins, install)} do
      {true, true} ->
        :ok

      {false, false} ->
        :ok

      {true, false} ->
        invalid("an Oban peer that can lead requires the install's maintenance cron entry")

      {false, true} ->
        invalid("the Oban maintenance cron node must be able to lead")
    end
  end

  def verify(_install, _config), do: invalid("Oban configuration is invalid")

  defp put_cron(config, entries) do
    case Keyword.fetch(config, :cron) do
      {:ok, table} when is_list(table) ->
        Keyword.put(config, :cron, merge_entries(table, entries))

      _ ->
        plugins = Keyword.get(config, :plugins) || []
        {cron, other} = Enum.split_with(plugins, &(plugin_module(&1) in @cron_plugins))

        {plugin, opts} =
          case cron do
            [{plugin, opts}] -> {plugin, opts}
            [plugin] -> {plugin, []}
            [] -> {Oban.Plugins.Cron, []}
          end

        table = merge_entries(Keyword.get(opts, :crontab, []), entries)
        Keyword.put(config, :plugins, other ++ [{plugin, Keyword.put(opts, :crontab, table)}])
    end
  end

  defp merge_entries(table, entries) do
    names = Enum.map(entries, &install_name/1)
    Enum.reject(table, &(install_name(&1) in names)) ++ entries
  end

  defp scheduled?(plugins, install) do
    {expression, _worker, _opts} = entry(install)
    requested = inspect(install)

    Enum.any?(plugins, fn
      {plugin, opts} when plugin in @cron_plugins ->
        Enum.any?(Keyword.get(opts, :crontab, []), fn
          {^expression, MaintenanceWorker, job} = row ->
            install_name(row) == requested and
              Keyword.get(job, :queue, @queue) in [@queue, Atom.to_string(@queue)]

          _ ->
            false
        end)

      _ ->
        false
    end)
  end

  defp can_lead?(false), do: false
  defp can_lead?({Oban.Peers.Isolated, opts}), do: Keyword.get(opts, :leader?, true)
  defp can_lead?(_peer), do: true

  defp plugin_module({plugin, _options}), do: plugin
  defp plugin_module(plugin), do: plugin

  defp install_name({_expression, MaintenanceWorker, options}) do
    args = Keyword.get(options, :args, %{})
    Map.get(args, :install) || Map.get(args, "install")
  end

  defp install_name(_entry), do: nil

  defp entry(install) do
    settings = Install.settings(install)
    expression = cron(settings.every) || raise ArgumentError, "invalid Oban maintenance cadence"

    {expression, MaintenanceWorker,
     args: %{install: inspect(install)}, unique: [period: settings.every, keys: [:install]]}
  end

  defp invalid(message), do: {:error, Error.new(:install_mismatch, message)}
end
