# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {Task.Supervisor, name: AshOnetime.TaskSupervisor},
        {Registry, keys: :unique, name: AshOnetime.Install.Registry}
      ],
      strategy: :one_for_one,
      name: AshOnetime.Supervisor
    )
  end
end
