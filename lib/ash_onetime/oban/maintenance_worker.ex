# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Oban.Worker) do
  defmodule AshOnetime.Oban.MaintenanceWorker do
    @moduledoc """
    Runs the declared maintenance pass for an installation.

    See [Scheduling maintenance](../../../documentation/topics/operations/operations.md#install-and-schedule-maintenance).
    """

    use Oban.Worker,
      queue: :ash_onetime_maintenance,
      max_attempts: 3,
      unique: [
        fields: [:worker, :args],
        keys: [:install],
        states: [:available, :scheduled, :executing, :retryable],
        period: 3_600
      ]

    alias AshOnetime.{Install, Maintenance}

    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"install" => name}}) when is_binary(name) do
      with {:ok, install} <- declared_install(name),
           {:ok, _report} <- Maintenance.run(install) do
        :ok
      end
    end

    def perform(_job), do: {:discard, :invalid_install}

    defp declared_install(name) when byte_size(name) in 1..255 do
      install = Module.safe_concat([name])

      if Install.declared?(install),
        do: {:ok, install},
        else: {:discard, :invalid_install}
    rescue
      ArgumentError -> {:discard, :invalid_install}
    end

    defp declared_install(_name), do: {:discard, :invalid_install}
  end
end
