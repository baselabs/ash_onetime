# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Gen.UpgradeTest do
  use AshOnetime.Test.ExternalStateCase, async: false

  alias AshOnetime.Test.{Migration, SchemaFixture, ShippedMigrations, StoreCase, UnnamedRepo}
  alias Mix.Tasks.AshOnetime.Gen.LogicalPartitions
  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: Generator

  @moduletag install_in_test: true
  @install_version 20_260_101_000_000
  @timestamp "20260102000000"
  @claims "ash_onetime_idempotency_claims"
  @ledger_objects ~w(
    ash_onetime_effect_outcomes
    ash_onetime_external_state_restore
    ash_onetime_idempotency_claims_cleanup_index
    ash_onetime_idempotency_claims_hold_index
    ash_onetime_maintenance_runs
  )

  setup do
    path = Path.join(System.tmp_dir!(), "ao_generated_upgrade_#{Ecto.UUID.generate()}")
    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    {:ok, path: path}
  end

  for split <- [false, true] do
    @split split
    @layout if(split, do: "separate ledger and journal", else: "shared ledger and journal")

    test "migrates a shipped 1.0 install with #{@layout}", c do
      ledger = if @split, do: create_schema!(c, c.schema <> "'$replace$"), else: c.schema
      primary = catalog(c, "public")
      opts = [dynamic_repo: c.owner_repo, log: false]
      write_install!(c.path, "v1.0.0", Repo)

      assert [@install_version] ==
               Ecto.Migrator.run(Repo, c.path, :up, opts ++ [prefix: ledger, all: true])

      {journal, flags} =
        if @split do
          SQL.query!(
            c.owner_repo,
            "ALTER TABLE #{q(ledger)}.schema_migrations SET SCHEMA #{q(c.schema)}",
            []
          )

          {c.schema, ["--prefix", ledger]}
        else
          {ledger, []}
        end

      args = generator_args(c.path, Repo) ++ flags

      # An existing logical upgrade must sort before the hold even at the same timestamp.
      if @split, do: LogicalPartitions.run(args)
      generate_chain!(c, args)

      opts = [prefix: journal] ++ opts
      versions = upgrade_versions(c.path, 4)
      assert Ecto.Migrator.run(Repo, c.path, :up, opts ++ [all: true]) == versions
      assert_upgraded(c, ledger)

      assert Ecto.Migrator.run(Repo, c.path, :down, opts ++ [step: 4]) == Enum.reverse(versions)
      assert_rolled_back(c, ledger)
      assert catalog(c, "public") == primary

      assert [[@install_version]] ==
               SQL.query!(
                 c.owner_repo,
                 "SELECT version FROM #{q(journal)}.schema_migrations",
                 []
               ).rows
    end
  end

  test "migrates both directions with an unnamed Repo and neither prefix option", c do
    repo =
      connection!(c, :owner, 2,
        repo_module: UnnamedRepo,
        parameters: [search_path: q(c.schema)]
      )

    assert Process.whereis(UnnamedRepo) == nil
    assert SQL.query!(repo, "SELECT current_schema()", []).rows == [[c.schema]]
    write_install!(c.path, "v1.0.0", UnnamedRepo)
    opts = [dynamic_repo: repo, log: false]

    assert [@install_version] == Ecto.Migrator.run(UnnamedRepo, c.path, :up, opts ++ [all: true])

    generate_chain!(c, generator_args(c.path, UnnamedRepo))
    versions = upgrade_versions(c.path, 4)

    assert Ecto.Migrator.run(UnnamedRepo, c.path, :up, opts ++ [all: true]) == versions
    assert_upgraded(c, c.schema)

    assert Ecto.Migrator.run(UnnamedRepo, c.path, :down, opts ++ [step: 4]) ==
             Enum.reverse(versions)

    assert_rolled_back(c, c.schema)
  end

  test "renderer upgrades restore routines when the rollback has a different search path", c do
    writer = connection!(c, :owner, 2, parameters: [search_path: q(c.schema)])
    write_install!(c.path, "v1.1.0", Repo)

    assert [@install_version] ==
             Ecto.Migrator.run(Repo, c.path, :up, prefix: c.schema, dynamic_repo: writer)

    File.write!(
      Path.join(c.path, "20260102000000_add_ash_onetime_operation_hold.exs"),
      Generator.render_operation_hold_upgrade(Repo, [])
    )

    File.write!(
      Path.join(c.path, "20260102000001_add_ash_onetime_external_state.exs"),
      Generator.render_external_state_upgrade(Repo, prefix: c.schema)
    )

    assert SQL.query!(writer, "SELECT current_schema()", []).rows == [[c.schema]]
    opts = [prefix: c.schema, log: false]
    versions = upgrade_versions(c.path, 2)

    assert Ecto.Migrator.run(Repo, c.path, :up, [dynamic_repo: writer, all: true] ++ opts) ==
             versions

    assert_pinned(c, c.schema)
    assert "ash_onetime_idempotency_claims_hold_check" in claim_constraints(c, c.schema)
    assert "ash_onetime_guard_effect_outcome" in catalog(c, c.schema)
    assert SQL.query!(c.owner_repo, "SELECT current_schema()", []).rows != [[c.schema]]

    rollback_opts = [dynamic_repo: c.owner_repo, step: 2] ++ opts
    assert Ecto.Migrator.run(Repo, c.path, :down, rollback_opts) == Enum.reverse(versions)

    refute "ash_onetime_idempotency_claims_hold_check" in claim_constraints(c, c.schema)
    refute "ash_onetime_guard_effect_outcome" in catalog(c, c.schema)
    assert "ash_onetime_guard_idempotency_delete" in catalog(c, c.schema)
  end

  test "hold upgrade and rollback pin the guard functions outside the caller search path", c do
    write_install!(c.path, "v1.1.0", Repo)
    opts = [prefix: c.schema, dynamic_repo: c.owner_repo, log: false]
    assert [@install_version] == Ecto.Migrator.run(Repo, c.path, :up, [all: true] ++ opts)

    File.write!(
      Path.join(c.path, "20260102000000_add_ash_onetime_operation_hold.exs"),
      Generator.render_operation_hold_upgrade(Repo, [])
    )

    names = ~w(
      ash_onetime_cleanup_idempotency
      ash_onetime_guard_idempotency_delete
      ash_onetime_guard_nonce_delete
    )

    assert [20_260_102_000_000] == Ecto.Migrator.run(Repo, c.path, :up, [all: true] ++ opts)
    assert_pinned(c, c.schema, names)
    assert_nonce_guard(c)

    assert [20_260_102_000_000] == Ecto.Migrator.run(Repo, c.path, :down, [step: 1] ++ opts)
    assert_pinned(c, c.schema, names)
    assert_nonce_guard(c)
  end

  test "the same generated hash upgrade uses a public or ledger migration journal", c do
    write_install!(c.path, "v1.1.0", Repo, hash_partitions: 2)
    opts = [dynamic_repo: c.owner_repo, log: false, all: true]

    assert [@install_version] ==
             Ecto.Migrator.run(Repo, c.path, :up, [prefix: c.schema] ++ opts)

    args = generator_args(c.path, Repo) ++ ["--prefix", c.schema, "--operation-hold"]
    Generator.run(args)
    versions = upgrade_versions(c.path, 2)
    File.rm!(Path.join(c.path, "#{@install_version}_install_ash_onetime.exs"))
    admin = StoreCase.start_unboxed_repo!()
    public_objects = catalog(c, "public")

    for {journal, repo} <- [{"public", admin}, {c.schema, c.owner_repo}] do
      migration_opts = [prefix: journal, dynamic_repo: repo, log: false, all: true]
      assert Ecto.Migrator.run(Repo, c.path, :up, migration_opts) == versions

      indexes = catalog(c, c.schema)
      assert "ash_onetime_idempotency_claims_hold_index_p0" in indexes
      assert "ash_onetime_idempotency_claims_hold_index_p1" in indexes

      assert Ecto.Migrator.run(Repo, c.path, :down, migration_opts) == Enum.reverse(versions)
      refute "ash_onetime_idempotency_claims_hold_index_p0" in catalog(c, c.schema)
      refute "ash_onetime_idempotency_claims_hold_index_p1" in catalog(c, c.schema)
      assert catalog(c, "public") == public_objects
    end
  end

  test "operation hold updates a shipped fact trigger whose routine lives with its table", c do
    facts = create_schema!(c, c.schema <> "_facts")
    write_install!(c.path, "v1.1.0", Repo)

    opts = [dynamic_repo: c.owner_repo, log: false, all: true]
    assert [@install_version] == Ecto.Migrator.run(Repo, c.path, :up, [prefix: c.schema] ++ opts)

    facts_source =
      ShippedMigrations.render("v1.9.0", :render_fact_tables, Repo, fact_tables: ["facts"])

    :ok = SchemaFixture.migrate!(%{c | schema: facts}, facts_source)

    assert fact_trigger(c, facts) == [["O", facts]]

    path = Generator.run(generator_args(c.path, Repo) ++ ["--operation-hold"])
    assert File.exists?(path)
    assert length(Ecto.Migrator.run(Repo, c.path, :up, [prefix: c.schema] ++ opts)) == 2
    assert fact_trigger(c, facts) == [["A", facts]]
  end

  test "generated fresh install and fact migrations run with distinct versions", c do
    ledger = create_schema!(c, c.schema <> "_ledger")
    args = generator_args(c.path, Repo) ++ ["--prefix", ledger, "--fact-tables", "facts"]
    Generator.run(args)

    opts = [prefix: c.schema, dynamic_repo: c.owner_repo, log: false, all: true]

    assert [20_260_102_000_000, 20_260_102_000_001] ==
             Ecto.Migrator.run(Repo, c.path, :up, opts)

    assert @claims in catalog(c, ledger)
    refute @claims in catalog(c, c.schema)
    assert fact_trigger(c, c.schema) == [["A", c.schema]]
    assert fact_trigger(c, ledger) == []
    assert_pinned(c, c.schema, ~w(ash_onetime_fact_append_only ash_onetime_fact_tags_valid))
  end

  defp generate_chain!(c, arguments) do
    {:config, app, key} = Migration.role_config(c.maintainer)

    Generator.run(
      arguments ++ ["--operation-hold", "--maintenance", "--role-config", "#{app}:#{key}"]
    )
  end

  defp generator_args(path, repo) do
    ["--repo", inspect(repo), "--migrations-path", path, "--timestamp", @timestamp]
  end

  defp write_install!(path, release, repo, opts \\ []) do
    File.write!(
      Path.join(path, "#{@install_version}_install_ash_onetime.exs"),
      ShippedMigrations.render(release, :render, repo, [partition_start: ~D[2000-01-01]] ++ opts)
    )
  end

  defp upgrade_versions(path, count) do
    names = path |> Path.join("*.exs") |> Path.wildcard() |> Enum.map(&Path.basename/1)

    upgrades =
      if count == 4,
        do: ~w(logical_partitions operation_hold external_state maintenance),
        else: Enum.take(~w(operation_hold external_state maintenance), count)

    assert [install | migrations] = names
    assert install == "#{@install_version}_install_ash_onetime.exs"

    assert Enum.map(migrations, &(&1 |> String.split("_", parts: 2) |> List.last())) ==
             Enum.map(upgrades, &"add_ash_onetime_#{&1}.exs")

    versions = Enum.map(migrations, &(&1 |> String.slice(0, 14) |> String.to_integer()))
    assert length(Enum.uniq(versions)) == count
    versions
  end

  defp create_schema!(c, schema) do
    SQL.query!(c.owner_repo, "CREATE SCHEMA #{q(schema)}", [])

    on_exit(fn ->
      SQL.query!(
        c.owner_repo,
        "DROP SCHEMA IF EXISTS #{q(Postgres.routine_schema(schema))} CASCADE",
        []
      )

      SQL.query!(c.owner_repo, "DROP SCHEMA IF EXISTS #{q(schema)} CASCADE", [])
    end)

    schema
  end

  defp assert_upgraded(c, schema) do
    objects = catalog(c, schema)
    assert Enum.all?(@ledger_objects, &(&1 in objects))
    assert "ash_onetime_guard_effect_outcome" in catalog(c, Postgres.routine_schema(schema))
    assert "ash_onetime_idempotency_update_guard" in catalog(c, schema)
    assert "ash_onetime_idempotency_claims_hold_check" in claim_constraints(c, schema)
  end

  defp assert_rolled_back(c, schema) do
    objects = catalog(c, schema)
    refute Enum.any?(@ledger_objects, &(&1 in objects))
    assert "ash_onetime_idempotency_claims_retain_until_index" in objects
    assert "ash_onetime_idempotency_delete_guard" in objects
    assert "ash_onetime_guard_idempotency_delete" in objects
    assert catalog(c, Postgres.routine_schema(schema)) == []
    refute "ash_onetime_idempotency_claims_hold_check" in claim_constraints(c, schema)
    refute "ash_onetime_logical_partitions_restore" in objects

    assert SQL.query!(
             c.owner_repo,
             "SELECT #{q(schema)}.ash_onetime_cleanup_idempotency(1)",
             []
           ).rows == [[0]]

    assert SQL.query!(
             c.owner_repo,
             """
             SELECT pg_get_constraintdef(oid) FROM pg_constraint
             WHERE conrelid = $1::text::regclass AND contype = 'p'
             """,
             [q(schema) <> ".ash_onetime_response_payloads"]
           ).rows == [["PRIMARY KEY (partition_date, claim_id)"]]
  end

  defp claim_constraints(c, schema) do
    SQL.query!(
      c.owner_repo,
      "SELECT conname FROM pg_constraint WHERE conrelid=$1::text::regclass AND convalidated",
      [q(schema) <> ".#{@claims}"]
    ).rows
    |> List.flatten()
  end

  defp catalog(c, schema) do
    SQL.query!(
      c.owner_repo,
      """
      SELECT name FROM (
        SELECT c.relname AS name FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
          WHERE n.nspname=$1
        UNION ALL
        SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
          WHERE n.nspname=$1
        UNION ALL
        SELECT t.tgname FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
          JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=$1 AND NOT t.tgisinternal
      ) objects ORDER BY name
      """,
      [schema]
    ).rows
    |> List.flatten()
  end

  defp assert_pinned(c, schema, names \\ []) do
    rows =
      SQL.query!(
        c.owner_repo,
        """
        SELECT coalesce('search_path=pg_catalog, pg_temp'=ANY(p.proconfig),false)
        FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname=$1 AND
          (p.proname=ANY($2::text[]) OR ($2::text[]='{}' AND p.proname LIKE 'ash_onetime_%'))
        """,
        [schema, names]
      ).rows

    assert rows != []
    assert Enum.all?(rows, &(&1 == [true]))
  end

  defp assert_nonce_guard(c) do
    SQL.query!(
      c.owner_repo,
      """
      INSERT INTO #{rel(c, "ash_onetime_nonce_claims")}
        (id,operation_hash,scope_hash,key_hash,issued_at,verifier_id,admitted_at,retain_until,inserted_at)
      VALUES (gen_random_uuid(),sha256('operation'),sha256('scope'),sha256('key'),
        now(),'test',now(),now()+interval '1 day',now())
      """,
      []
    )

    assert_raise Postgrex.Error, ~r/inside its retention horizon/, fn ->
      SQL.query!(c.owner_repo, "DELETE FROM #{rel(c, "ash_onetime_nonce_claims")}", [])
    end

    SQL.query!(c.owner_repo, "TRUNCATE #{rel(c, "ash_onetime_nonce_claims")}", [])
  end

  defp fact_trigger(c, schema) do
    SQL.query!(
      c.owner_repo,
      """
      SELECT t.tgenabled::text,n.nspname::text FROM pg_trigger t
        JOIN pg_proc p ON p.oid=t.tgfoid JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE t.tgrelid=to_regclass($1) AND t.tgname='facts_append_only'
      """,
      [q(schema) <> ".facts"]
    ).rows
  end
end
