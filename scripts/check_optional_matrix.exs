# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.OptionalMatrix do
  @moduledoc false

  # Optional integrations compile only when their dependencies are present.
  # Resolved versions must meet the security floors.
  # Exact vulnerable pins must fail resolution against this package (ADR 0004).
  @cases [
    {"none", [], %{plug: false, oban: false, igniter: false}},
    {"plug", [{:plug, "== 1.20.4"}], %{plug: true, oban: false, igniter: false}},
    {"oban", [{:oban, "~> 2.23"}], %{plug: false, oban: true, igniter: false}},
    {"igniter", [{:igniter, "~> 0.8"}], %{plug: false, oban: false, igniter: true}},
    {"all", [{:plug, "~> 1.20"}, {:oban, "~> 2.23"}, {:igniter, "~> 0.8"}],
     %{plug: true, oban: true, igniter: true}},
    {"mint-pin", [{:mint, "~> 1.9"}], %{plug: false, oban: false, igniter: false}},
    {"mint-floor", [{:mint, "== 1.12.0"}], %{plug: false, oban: false, igniter: false}},
    {"core-floors",
     [
       ash: "== 3.40.1",
       ash_postgres: "== 2.15.2",
       ash_sql: "== 0.9.1",
       db_connection: "== 2.10.3",
       postgrex: "== 0.22.4"
     ], %{plug: false, oban: false, igniter: false}}
  ]

  # Exact advised pins that must CONFLICT with ash_onetime's published floors: a
  # consumer cannot hold these versions alongside this package. deps.get failing is
  # the non-vacuous proof the floors bind in a real resolution.
  @conflict_cases [
    {"ash-conflict", {:ash, "== 3.40.0"}},
    {"igniter-conflict", {:igniter, "== 0.8.3"}},
    {"mint-conflict", {:mint, "== 1.11.0"}},
    {"ash-sql-0.8.4-conflict", {:ash_sql, "== 0.8.4"}},
    {"ash-sql-0.8.5-conflict", {:ash_sql, "== 0.8.5"}},
    {"ash-sql-0.9.0-conflict", {:ash_sql, "== 0.9.0"}},
    {"db-connection-conflict", {:db_connection, "== 2.10.2"}},
    {"plug-conflict", {:plug, "== 1.20.3"}},
    {"postgrex-conflict", {:postgrex, "== 0.22.3"}}
  ]

  @owned_applications [
    :ash,
    :ash_postgres,
    :crypto,
    :ecto_sql,
    :elixir,
    :jason,
    :kernel,
    :logger,
    :postgrex,
    :spark,
    :stdlib,
    :telemetry
  ]

  def main do
    package = File.cwd!()

    {cases, conflicts} =
      case System.argv() do
        [] ->
          {@cases, @conflict_cases}

        ["--case", name] ->
          selected = Enum.filter(@cases, &(elem(&1, 0) == name))
          if selected == [], do: raise("unknown optional case #{name}")
          {selected, []}

        _ ->
          raise "usage: mix run scripts/check_optional_matrix.exs [--case NAME]"
      end

    temporary =
      Path.join(System.tmp_dir!(), "ash_onetime_optional_#{System.unique_integer([:positive])}")

    try do
      Enum.each(cases, &run_case!(&1, package, temporary))
      Enum.each(conflicts, &run_conflict_case!(&1, package, temporary))

      IO.puts(
        "optional dependency matrix passed: " <>
          Enum.map_join(cases, ", ", &elem(&1, 0)) <>
          " (+ conflict proofs: " <> Enum.map_join(conflicts, ", ", &elem(&1, 0)) <> ")"
      )
    after
      File.rm_rf!(temporary)
    end
  end

  defp run_conflict_case!({name, pinned}, package, temporary) do
    project = Path.join(temporary, name)
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "mix.exs"), mixfile(package, [pinned]))
    File.write!(Path.join(project, "lib/consumer.ex"), "defmodule OptionalConsumer do\nend\n")

    environment = [
      {"MIX_ENV", "prod"},
      {"MIX_BUILD_PATH", Path.join(project, "_build")},
      {"MIX_DEPS_PATH", Path.join(project, "deps")}
    ]

    {output, status} =
      System.cmd("mix", ["deps.get"],
        cd: project,
        env: environment,
        stderr_to_stdout: true
      )

    IO.puts(output)

    if status == 0 do
      raise "conflict case #{name} resolved an advised pin (#{inspect(pinned)}) — " <>
              "ash_onetime's security floor did not participate in resolution"
    end

    unless output =~ "version solving failed" do
      raise "conflict case #{name} failed deps.get for an unexpected reason (expected " <>
              "a version-resolution conflict, got the output above)"
    end

    IO.puts("conflict case #{name}: advised pin correctly refused by the security floor")
  end

  defp run_case!({name, dependencies, expected}, package, temporary) do
    project = Path.join(temporary, name)
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "mix.exs"), mixfile(package, dependencies))
    File.write!(Path.join(project, "lib/consumer.ex"), "defmodule OptionalConsumer do\nend\n")

    environment = [
      {"MIX_ENV", "prod"},
      {"MIX_BUILD_PATH", Path.join(project, "_build")},
      {"MIX_DEPS_PATH", Path.join(project, "deps")}
    ]

    command!(name, project, environment, ["deps.get"])
    command!(name, project, environment, ["hex.audit"])
    command!(name, project, environment, ["compile", "--warnings-as-errors"])

    expression = """
    actual = %{
      cache: Code.ensure_loaded?(AshOnetime.Cache.None),
      plug: Code.ensure_loaded?(AshOnetime.Plug),
      oban: Code.ensure_loaded?(AshOnetime.Oban.MaintenanceWorker),
      igniter:
        Code.ensure_loaded?(Mix.Tasks.AshOnetime.Install) and
          function_exported?(Mix.Tasks.AshOnetime.Install, :igniter, 1)
    }
    expected = #{inspect(Map.put(expected, :cache, true))}
    if actual != expected, do: raise("optional module mismatch: \#{inspect(actual)}")

    applications = Application.spec(:ash_onetime, :applications) |> Enum.sort()
    if applications != #{inspect(@owned_applications)} do
      raise("ash_onetime runtime applications drifted: \#{inspect(applications)}")
    end

    # Check the exact core floors and the minimums for the optional integrations.
    # The conflict cases prove the requirements reject advised versions.
    resolved = fn app -> app |> Application.spec(:vsn) |> List.to_string() end

    if #{inspect(name)} == "core-floors" do
      floors = [
        ash: "3.40.1",
        ash_postgres: "2.15.2",
        ash_sql: "0.9.1",
        db_connection: "2.10.3",
        postgrex: "0.22.4"
      ]

      for {app, expected_version} <- floors do
        unless resolved.(app) == expected_version,
          do: raise("core floor mismatch: \#{app}=\#{resolved.(app)}")
      end
    end

    if actual.plug and not Version.match?(resolved.(:plug), ">= 1.20.4") do
      raise("plug resolved to \#{resolved.(:plug)} — the security floor did not bind")
    end

    if #{name == "plug"} and resolved.(:plug) != "1.20.4" do
      raise("plug case must execute the exact patched minimum 1.20.4")
    end

    if actual.igniter do
      unless Version.match?(resolved.(:igniter), ">= 0.8.4") do
        raise("igniter resolved to \#{resolved.(:igniter)} — the security floor did not bind")
      end
    end

    if Code.ensure_loaded?(Mint.HTTP) do
      unless Version.match?(resolved.(:mint), ">= 1.12.0") do
        raise("mint resolved to \#{resolved.(:mint)} — the security floor did not bind")
      end
    end

    if #{name == "mint-pin"} do
      unless Code.ensure_loaded?(Mint.HTTP) and Version.match?(resolved.(:mint), ">= 1.12.0") do
        raise("mint-pin case: mint must resolve to >= 1.12.0 over the consumer's ~> 1.9 pin")
      end
    end

    if #{name == "mint-floor"} do
      unless Code.ensure_loaded?(Mint.HTTP) and resolved.(:mint) == "1.12.0" do
        raise("mint-floor case must execute the exact patched minimum 1.12.0")
      end
    end

    IO.puts("optional case #{name}: \#{inspect(actual)} security floors checked")
    """

    command!(name, project, environment, ["run", "--no-compile", "-e", expression])
  end

  defp command!(name, project, environment, arguments) do
    {output, status} =
      System.cmd("mix", arguments,
        cd: project,
        env: environment,
        stderr_to_stdout: true
      )

    IO.puts(output)
    if status != 0, do: raise("optional case #{name} failed: mix #{Enum.join(arguments, " ")}")
  end

  defp mixfile(package, dependencies) do
    dependencies = [{:ash_onetime, [path: package]} | dependencies]

    rendered =
      Enum.map_join(dependencies, ",\n      ", fn
        {name, options} when is_list(options) -> inspect({name, options})
        dependency -> inspect(dependency)
      end)

    """
    defmodule OptionalConsumer.MixProject do
      use Mix.Project

      def project do
        [app: :optional_consumer, version: "0.1.0", elixir: "~> 1.20", deps: deps()]
      end

      def application, do: [extra_applications: [:logger]]

      defp deps do
        [
          #{rendered}
        ]
      end
    end
    """
  end
end

AshOnetime.OptionalMatrix.main()
