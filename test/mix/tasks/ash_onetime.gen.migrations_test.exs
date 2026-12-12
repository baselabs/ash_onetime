# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Gen.MigrationsTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Test.Repo
  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox

  alias Mix.Tasks.AshOnetime.Gen.LogicalPartitions
  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: GenerateMigrations

  setup do
    temporary =
      Path.join(System.tmp_dir!(), "ash_onetime_generator_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(temporary) end)
    {:ok, temporary: temporary}
  end

  test "generates the reversible unpartitioned migration from the shipped template", %{
    temporary: temporary
  } do
    path = run_generator(temporary, [])
    source = File.read!(path)

    assert source =~ "id uuid NOT NULL"
    assert source =~ "PRIMARY KEY (id)"
    refute source =~ "count = 4"

    assert source =~
             ~S|CHECK (octet_length(encoded_response) <= #{@payload_ceiling})|

    assert source =~ "ash_onetime_response_payloads_default"
    assert source =~ "def down do"
  end

  test "generates native hash claim partitions only with a valid paired option", %{
    temporary: temporary
  } do
    path = run_generator(temporary, ["--claims", "hash", "--claim-partitions", "4"])
    source = File.read!(path)

    assert source =~ "PRIMARY KEY (operation_hash, logical_partition, id)"
    assert source =~ "PARTITION BY HASH (operation_hash)"
    assert source =~ "count = 4"
    assert source =~ ~S|FOR VALUES WITH (MODULUS #{count}, REMAINDER #{remainder})|

    second_path = Path.join(temporary, "missing-pair")

    assert_raise Mix.Error, ~r/requires --claim-partitions/, fn ->
      run_generator(second_path, ["--claims", "hash"])
    end

    assert File.ls!(second_path) == []
  end

  test "refuses duplicate install generation", %{temporary: temporary} do
    _path = run_generator(temporary, [])

    assert_raise Mix.Error, ~r/already exists/, fn ->
      run_generator(temporary, [])
    end
  end

  test "explicit status roles are configured outside the generated migration", %{temporary: path} do
    File.mkdir_p!(path)

    File.write!(Path.join(path, "mix.exs"), """
    defmodule Example.MixProject do
      use Mix.Project

      def project, do: [app: :example, version: "0.1.0"]
    end
    """)

    file =
      File.cd!(path, fn ->
        GenerateMigrations.run([
          "--repo",
          inspect(Repo),
          "--migrations-path",
          path,
          "--status-role",
          "first_status",
          "--status-role",
          "second_status"
        ])
      end)

    source = File.read!(file)
    refute source =~ "first_status"
    refute source =~ "second_status"
    assert source =~ "@status_roles_config {:config, :example, :status_roles}"

    assert Config.Reader.read!(Path.join(path, "config/config.exs"))[:example][:status_roles] ==
             ["first_status", "second_status"]
  end

  test "maintenance generation requires its predecessors and carries role references",
       %{temporary: path} do
    arguments = [
      "--repo",
      inspect(Repo),
      "--migrations-path",
      path,
      "--prefix",
      "store",
      "--maintenance",
      "--role-config",
      "ash_onetime:test_maintainer",
      "--status-role-config",
      "ash_onetime:test_status_roles",
      "--timestamp",
      "20261113000000"
    ]

    assert_raise Mix.Error, ~r/requires the 2.0 operation-hold migration/, fn ->
      GenerateMigrations.run(arguments)
    end

    File.mkdir_p!(path)

    File.write!(
      Path.join(path, "20261112000000_add_ash_onetime_operation_hold.exs"),
      "# applied predecessor\n"
    )

    File.write!(
      Path.join(path, "20261112000001_add_ash_onetime_external_state.exs"),
      "# applied predecessor\n"
    )

    generated = GenerateMigrations.run(arguments)
    assert Path.basename(generated) == "20261113000000_add_ash_onetime_maintenance.exs"

    assert File.read!(generated) ==
             GenerateMigrations.render_maintenance_upgrade(Repo,
               prefix: "store",
               maintenance_role: {:config, :ash_onetime, :test_maintainer},
               status_roles: {:config, :ash_onetime, :test_status_roles}
             )

    assert File.read!(generated) =~ "Application.fetch_env!"
    refute File.read!(generated) =~ "store_maintenance"

    assert_raise ArgumentError, ~r/config reference/, fn ->
      GenerateMigrations.render(Repo, maintenance_role: "literal")
    end

    assert_raise ArgumentError, ~r/config reference/, fn ->
      GenerateMigrations.render(Repo, status_roles: ["literal"])
    end

    assert_raise Mix.Error, ~r/already exists/, fn -> GenerateMigrations.run(arguments) end

    assert_raise Mix.Error, ~r/requires --role-config/, fn ->
      GenerateMigrations.run(["--repo", inspect(Repo), "--maintenance"])
    end
  end

  test "generates a fact-table migration only with --fact-tables", %{temporary: temporary} do
    plain = Path.join(temporary, "plain")
    path = run_generator(plain, [])
    assert Path.wildcard(Path.join(plain, "*_ash_onetime_context_boundary_facts.exs")) == []
    assert File.exists?(path)

    facts_dir = Path.join(temporary, "facts")

    facts_path =
      run_generator(
        facts_dir,
        ["--fact-tables", "ledger_facts,payment_facts", "--timestamp", "20261108000000"]
      )

    assert Path.basename(facts_path) == "20261108000001_ash_onetime_context_boundary_facts.exs"

    source = File.read!(facts_path)
    # The table names are emitted as a literal list and interpolated at
    # migration-run time through the same q/1 helper the install migration uses.
    assert source =~ ~S|for table <- ["ledger_facts", "payment_facts"] do|
    assert source =~ ~S|CREATE TABLE #{q(table)} (|
    assert source =~ "seq bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY"
    assert source =~ "tags text[] NOT NULL"
    assert source =~ ~S|USING gin (tags)|
    assert source =~ "ash_onetime_fact_append_only"
    assert source =~ "def down do"

    assert source =~
             GenerateMigrations.render_fact_tables(Repo,
               fact_tables: ["ledger_facts", "payment_facts"]
             )
  end

  # CREATE INDEX and CREATE TRIGGER names must stay unqualified: both land in
  # the table's schema automatically, and a qualified name is a syntax error
  # under a tenant prefix (the class the livebook gate caught).
  test "the fact-table migration runs up and down under a schema prefix", %{temporary: temporary} do
    File.mkdir_p!(temporary)
    source = GenerateMigrations.render_fact_tables(Repo, fact_tables: ["prefix_facts"])
    path = Path.join(temporary, "20261108000002_ash_onetime_context_boundary_facts.exs")
    File.write!(path, source)
    [{module, _}] = Code.compile_file(path)
    version = 2_026_110_800_002
    schema = "ash_onetime_facts_#{System.unique_integer([:positive])}"

    Sandbox.mode(Repo, :auto)

    try do
      SQL.query!(Repo, ~s{CREATE SCHEMA "#{schema}"}, [])

      for _round <- 1..2 do
        :ok = Ecto.Migrator.up(Repo, version, module, prefix: schema, log: false)
        :ok = Ecto.Migrator.down(Repo, version, module, prefix: schema, log: false)
      end

      :ok = Ecto.Migrator.up(Repo, version, module, prefix: schema, log: false)
    after
      SQL.query!(Repo, ~s{DROP SCHEMA IF EXISTS "#{schema}" CASCADE}, [])
      Sandbox.mode(Repo, :manual)
    end
  end

  test "the RLS-prune generator surface is gone: no flag, no migration, no template", %{
    temporary: temporary
  } do
    plain = Path.join(temporary, "plain")
    run_generator(plain, [])
    assert Path.wildcard(Path.join(plain, "*_ash_onetime_rls_prune.exs")) == []

    for extra <- [
          ["--rls-prune"],
          ["--rls-prune", "--app-role", "my_app"],
          ["--app-role", "my_app"]
        ] do
      assert_raise Mix.Error, ~r/invalid ash_onetime migration generator arguments/, fn ->
        path = Path.join(temporary, "invalid_#{System.unique_integer([:positive])}")
        File.mkdir_p!(path)
        Mix.Task.reenable("ash_onetime.gen.migrations")

        GenerateMigrations.run(
          ["--repo", inspect(Repo), "--migrations-path", path, "--timestamp", "20261109000000"] ++
            extra
        )
      end
    end

    assert File.exists?(
             :ash_onetime
             |> :code.priv_dir()
             |> to_string()
             |> Path.join("templates/migrations/rls_prune.exs")
           ) ==
             false
  end

  test "refuses reserved and malformed fact-table names", %{temporary: temporary} do
    for name <- ["ash_onetime_facts", "Bad-Name"] do
      path = Path.join(temporary, "invalid_#{System.unique_integer([:positive])}")

      assert_raise Mix.Error, ~r/fact table name/i, fn ->
        File.mkdir_p!(path)
        Mix.Task.reenable("ash_onetime.gen.migrations")

        GenerateMigrations.run([
          "--repo",
          inspect(Repo),
          "--migrations-path",
          path,
          "--fact-tables",
          name
        ])
      end

      assert Path.wildcard(Path.join(path, "*_ash_onetime_context_boundary_facts.exs")) == []
    end
  end

  test "generates the existing-install logical partition upgrade", %{temporary: temporary} do
    Mix.Task.reenable("ash_onetime.gen.logical_partitions")

    path =
      LogicalPartitions.run([
        "--repo",
        inspect(Repo),
        "--migrations-path",
        temporary,
        "--timestamp",
        "20260820143000"
      ])

    assert Path.basename(path) == "20260820143000_add_ash_onetime_logical_partitions.exs"
    assert File.read!(path) == GenerateMigrations.render_logical_partition_upgrade(Repo, [])
  end

  test "tenant migrations refuse a fixed install prefix", %{temporary: temporary} do
    for {task, flags} <- [
          {GenerateMigrations, ["--operation-hold"]},
          {LogicalPartitions, []}
        ] do
      args = ["--repo", inspect(Repo), "--migrations-path", temporary, "--tenants"]

      assert_raise Mix.Error,
                   ~r/tenant migrations use each tenant's prefix.*--migrations-path/,
                   fn -> task.run(args ++ ["--prefix", "store"] ++ flags) end

      refute File.exists?(temporary)
    end
  end

  test "generators refuse invalid PostgreSQL schema prefixes before writing", %{
    temporary: path
  } do
    for task <- [GenerateMigrations, LogicalPartitions],
        prefix <- ["", String.duplicate("é", 32), <<0>>, <<255>>] do
      assert_raise Mix.Error, ~r/--prefix.*1.*63.*UTF-8/, fn ->
        task.run(["--repo", inspect(Repo), "--migrations-path", path, "--prefix", prefix])
      end

      refute File.exists?(path)
    end
  end

  test "upgrade renderers accept an install schema", %{temporary: path} do
    schema = Path.basename(path)

    for render <- [
          &GenerateMigrations.render_logical_partition_upgrade/2,
          &GenerateMigrations.render_operation_hold_upgrade/2
        ] do
      assert render.(Repo, prefix: schema) =~ "@install_prefix #{inspect(schema)}"
    end
  end

  test "upgrade renderers name unsupported options" do
    for render <- [
          &GenerateMigrations.render_logical_partition_upgrade/2,
          &GenerateMigrations.render_operation_hold_upgrade/2
        ] do
      assert_raise ArgumentError, ~r/:unsupported/, fn -> render.(Repo, unsupported: true) end
    end
  end

  test "Hex package unpack contains exactly all migration templates", %{temporary: temporary} do
    package = Path.join(temporary, "package")

    {output, status} =
      System.cmd("mix", ["hex.build", "--unpack", "--output", package],
        cd: File.cwd!(),
        stderr_to_stdout: true
      )

    assert status == 0, output

    templates =
      package
      |> Path.join("priv/templates/**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, package))
      |> Enum.sort()

    assert templates == [
             "priv/templates/migrations/external_state.exs",
             "priv/templates/migrations/external_state/claims.sql",
             "priv/templates/migrations/external_state/outcomes.sql",
             "priv/templates/migrations/external_state/restore.sql",
             "priv/templates/migrations/fact_tables.exs",
             "priv/templates/migrations/hash_partitioned.exs",
             "priv/templates/migrations/install.exs",
             "priv/templates/migrations/logical_partitions.exs",
             "priv/templates/migrations/maintenance.exs",
             "priv/templates/migrations/maintenance/acl.sql",
             "priv/templates/migrations/maintenance/active.sql",
             "priv/templates/migrations/maintenance/capture.sql",
             "priv/templates/migrations/maintenance/cleanup_idempotency.sql",
             "priv/templates/migrations/maintenance/cleanup_nonce.sql",
             "priv/templates/migrations/maintenance/copy_policy.sql",
             "priv/templates/migrations/maintenance/edges.sql",
             "priv/templates/migrations/maintenance/eligible.sql",
             "priv/templates/migrations/maintenance/expire.sql",
             "priv/templates/migrations/maintenance/guard_idempotency.sql",
             "priv/templates/migrations/maintenance/guard_nonce.sql",
             "priv/templates/migrations/maintenance/guard_nonce_bound.sql",
             "priv/templates/migrations/maintenance/lock.sql",
             "priv/templates/migrations/maintenance/long_holder.sql",
             "priv/templates/migrations/maintenance/nonce_bound.sql",
             "priv/templates/migrations/maintenance/normalize.sql",
             "priv/templates/migrations/maintenance/policy.sql",
             "priv/templates/migrations/maintenance/prune.sql",
             "priv/templates/migrations/maintenance/raise_nonce_bound.sql",
             "priv/templates/migrations/maintenance/reap.sql",
             "priv/templates/migrations/maintenance/reference.sql",
             "priv/templates/migrations/maintenance/reference_legacy.sql",
             "priv/templates/migrations/maintenance/relations.sql",
             "priv/templates/migrations/maintenance/reset_acl.sql",
             "priv/templates/migrations/maintenance/roll.sql",
             "priv/templates/migrations/maintenance/runs.sql",
             "priv/templates/migrations/maintenance/settings.sql",
             "priv/templates/migrations/maintenance/shape.sql",
             "priv/templates/migrations/maintenance/shapes.sql",
             "priv/templates/migrations/maintenance/status.sql",
             "priv/templates/migrations/maintenance/trust.sql",
             "priv/templates/migrations/maintenance_helpers.exs",
             "priv/templates/migrations/maintenance_routines.exs",
             "priv/templates/migrations/operation_hold.exs"
           ]
  end

  defp run_generator(path, extra_arguments) do
    File.mkdir_p!(path)
    Mix.Task.reenable("ash_onetime.gen.migrations")

    GenerateMigrations.run(
      ["--repo", inspect(Repo), "--migrations-path", path] ++ extra_arguments
    )

    case Path.wildcard(Path.join(path, "*_ash_onetime_context_boundary_facts.exs")) do
      [facts] ->
        facts

      [] ->
        [generated] = Path.wildcard(Path.join(path, "*_install_ash_onetime.exs"))
        generated
    end
  end
end
