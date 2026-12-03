# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.MaintenanceColdTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Test.StoreCase
  alias Ecto.Adapters.SQL

  test "maintain and live doctor start the install Repo in separate cold VMs" do
    %{schema: schema} = StoreCase.install_store!()
    repo = StoreCase.start_unboxed_repo!()
    %{rows: [[role]]} = SQL.query!(repo, "SELECT current_user", [])

    for {task, extra, expected} <- [
          {"ash_onetime.maintain", [], "prune ok"},
          {"ash_onetime.doctor", ["--live"], "all checks passed"}
        ] do
      args = ["--install", "ColdOnetime" | extra]

      script = """
      if Process.whereis(AshOnetime.Test.Repo), do: raise("expected a cold Repo")
      Application.put_env(:ash_onetime, :cold_maintenance_role, #{inspect(role)})

      defmodule ColdOnetime do
        use AshOnetime.Install, otp_app: :ash_onetime

        install do
          repo AshOnetime.Test.Repo
          prefix #{inspect(schema)}
          maintenance_role {:config, :ash_onetime, :cold_maintenance_role}
        end

        maintenance do
          runner :external
        end
      end

      Mix.Task.run(#{inspect(task)}, #{inspect(args)})
      unless Process.whereis(AshOnetime.Test.Repo), do: raise("Repo was not started")
      """

      # The cold VM runs this build: mix test does not export MIX_ENV to the child.
      {output, code} =
        System.cmd("mix", ["run", "--no-start", "--no-compile", "-e", script],
          env: [{"MIX_ENV", Atom.to_string(Mix.env())}],
          stderr_to_stdout: true
        )

      assert code == 0, output
      assert output =~ expected
    end
  end
end
