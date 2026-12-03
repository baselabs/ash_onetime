# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store.RLSPruneTest do
  @moduledoc """
  Payload pruning decides DROP as the table owner inside a per-child savepoint.
  Lock, recheck OID/parent/owner/heap shape, remove FORCE locally, and count with
  row_security disabled: the result must be unfiltered or fail closed.

  Owner-driven tests use a non-superuser owner created by the isolated superuser
  bootstrap; ASH_ONETIME_RLS_PRUNE_TESTS=1 requires that substrate.
  """

  use ExUnit.Case, async: false

  alias AshOnetime.Test.Migration
  alias AshOnetime.Test.StoreCase

  alias AshOnetime.Store.Postgres
  alias AshOnetime.Store.Result
  alias AshOnetime.Test.ExitBoundary.Diagnostics
  alias AshOnetime.Test.Repo
  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: GenerateMigrations

  setup do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    # Functional probes allow the complete catalog audit before exercising DDL.
    # Contention cases below choose their own smaller, explicit pass budgets.
    put_prune_budget(5_000)
    :ok
  end

  @tenant_setting "ash_onetime.tenant"

  # Event triggers and postgres_fdw require an isolated superuser bootstrap.
  # ASH_ONETIME_RLS_PRUNE_TESTS=1 enables these tests and requires that substrate.
  # An insufficient enabled substrate must fail explicitly.
  @rls_prune_tier if System.get_env("ASH_ONETIME_RLS_PRUNE_TESTS") == "1",
                    do: [],
                    else: [
                      skip:
                        "set ASH_ONETIME_RLS_PRUNE_TESTS=1 on a superuser " <>
                          "bootstrap substrate (CI, or an ephemeral area run with DATABASE_URL " <>
                          "pointed at it for the command)"
                    ]

  # ------------------------------------------------------------------
  # Substrate
  # ------------------------------------------------------------------

  defp role_privileges(repo \\ Repo) do
    %{rows: [[superuser?, bypassrls?, createrole?]]} =
      SQL.query!(
        repo,
        "SELECT rolsuper, rolbypassrls, rolcreaterole FROM pg_roles WHERE rolname = current_user",
        []
      )

    %{superuser?: superuser?, bypassrls?: bypassrls?, createrole?: createrole?}
  end

  defp start_tenant_repo(base_url, tenant) do
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        url: base_url,
        pool: DBConnection.ConnectionPool,
        pool_size: 2,
        parameters: [{@tenant_setting, tenant}]
      )

    Process.unlink(repo)
    on_exit(fn -> stop_repo(repo) end)
    repo
  end

  defp stop_repo(repo) do
    if Process.alive?(repo) do
      try do
        GenServer.stop(repo, :normal, 5_000)
      catch
        :exit, _reason -> :ok
      end
    end
  end

  defp query_repo(Repo), do: Repo.get_dynamic_repo()
  defp query_repo(repo), do: repo

  defp query!(repo, sql, params \\ []) do
    case SQL.query(query_repo(repo), sql, params) do
      {:ok, result} ->
        result

      {:error, error} ->
        raise "query failed: #{Diagnostics.render(%{error: error, sql: sql})}"
    end
  end

  defp put_repo(repo) do
    previous = Repo.get_dynamic_repo()
    Repo.put_dynamic_repo(repo)
    on_exit(fn -> Repo.put_dynamic_repo(previous) end)
    :ok
  end

  defp base_url(%{privileged: true}), do: owner_url()
  defp base_url(%{privileged: false}), do: database_url()

  # A session whose every BEGIN is REPEATABLE READ (the startup-packet
  # default), so cleanup's own transaction sees the wrong isolation.
  defp start_rr_repo(base_url) do
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        url: base_url,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        parameters: [{"default_transaction_isolation", "repeatable read"}]
      )

    Process.unlink(repo)
    on_exit(fn -> stop_repo(repo) end)
    repo
  end

  @tag rls_partition_kept_mutation: true
  @tag rls_prune_unforce_mutation: true
  @tag rls_prune_count_mutation: true
  test "tenant-session cleanup under FORCE RLS drops the empty partition, keeps the occupied one, and still deletes claims" do
    # Give both real PostgreSQL probes the supported five-second pass budget.
    put_prune_budget(5_000)
    tier1 = tier1_substrate!()
    base_url = if(tier1.privileged, do: app_url(), else: database_url())

    %{prefix: prefix} = install_rls_store!(tier1)
    partition = partition_name(~D[2026-09-01])

    # Tenant B's replay payload sits alone in a past-month partition; tenant
    # A's claim is past retention and eligible for cleanup.
    insert_payload!(prefix, partition, "tenant-b", ~D[2026-09-15])
    insert_completed_claim!(prefix, "tenant-a", ~D[2026-09-10])

    tenant_a = start_tenant_repo(base_url, "tenant-a")

    # The tier-1 substrate's connection may hold CREATEROLE (the privileged
    # owner role); what it must never hold is superuser or BYPASSRLS.
    assert %{superuser?: false, bypassrls?: false} = role_privileges(tenant_a)

    put_repo(tenant_a)

    result = Postgres.cleanup(Postgres.for_repo(Repo, prefix), 100, 4)

    Repo.put_dynamic_repo(Repo)

    assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} = result
    assert partition_exists?(prefix, partition)
    refute partition_exists?(prefix, partition_name(~D[2026-08-01]))
    assert force_flagged?(prefix, partition)

    assert scalar!(
             tenant_a,
             "SELECT count(*) FROM #{prefix}.\"ash_onetime_idempotency_claims\"",
             []
           ) ==
             0

    tenant_b = start_tenant_repo(base_url, "tenant-b")

    assert scalar!(
             tenant_b,
             "SELECT count(*) FROM #{prefix}.\"ash_onetime_response_payloads\"",
             []
           ) == 1

    stop_repo(tenant_a)
    stop_repo(tenant_b)
    tier1_takedown(tier1)
  end

  @tag rls_isolation_precondition_mutation: true
  test "cleanup refuses when its transaction is not READ COMMITTED" do
    tier1 = tier1_substrate!()

    %{prefix: prefix} = install_rls_store!(tier1)
    partition = partition_name(~D[2026-09-01])
    insert_payload!(prefix, partition, "tenant-b", ~D[2026-09-15])

    rr_repo = start_rr_repo(base_url(tier1))
    put_repo(rr_repo)

    result = Postgres.cleanup(Postgres.for_repo(Repo, prefix), 100, 1)

    Repo.put_dynamic_repo(Repo)

    assert %Result{reason: :unsupported_isolation} = result
    assert partition_exists?(prefix, partition)
    stop_repo(rr_repo)
    tier1_takedown(tier1)
  end

  defp tier1_substrate! do
    if role_privileges().superuser? do
      substrate = rls_substrate!()

      %{
        install_repo: substrate.owner_repo,
        owner_role: substrate.owner_role,
        app_role: substrate.app_role,
        privileged: true
      }
    else
      %{base_url: database_url(), install_repo: Repo, privileged: false}
    end
  end

  defp owner_url, do: Process.get({__MODULE__, :owner_url})
  defp app_url, do: Process.get({__MODULE__, :app_url})

  defp tier1_takedown(%{privileged: false}), do: :ok

  defp tier1_takedown(%{install_repo: install_repo}) do
    stop_repo(install_repo)
  end

  @tag rls_child_policy_copy_mutation: true
  test "a rolled child carries the parent's policies, so a direct tenant read stays scoped" do
    tier1 = tier1_substrate!()
    base_url = if tier1.privileged, do: app_url(), else: base_url(tier1)

    %{prefix: prefix} = install_rls_store!(tier1)

    # roll_partitions (the library path) creates a child beyond the install
    # window; the copy under test is Postgres.copy_parent_row_security/3.
    put_repo(tier1.install_repo)
    {:ok, _} = Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 15)
    Repo.put_dynamic_repo(Repo)

    child = partition_name(shift_months(Date.beginning_of_month(Date.utc_today()), 14))
    assert partition_exists?(prefix, child)

    child_date = shift_months(Date.utc_today(), 14)

    for tenant <- ["tenant-a", "tenant-b"] do
      session = start_tenant_repo(base_url, tenant)

      query!(
        session,
        "INSERT INTO \"#{prefix}\".\"ash_onetime_response_payloads\" VALUES ($1, $2, $3::uuid, $4)",
        [tenant, child_date, Ecto.UUID.dump!(Ecto.UUID.generate()), <<0, 1>>]
      )

      stop_repo(session)
    end

    # A direct, by-name read of the child: each tenant session sees exactly
    # its own rows. Without the copied policies the child would answer every
    # session with a default deny (or, un-RLS-ed, with every tenant's rows).
    for tenant <- ["tenant-a", "tenant-b"] do
      session = start_tenant_repo(base_url, tenant)

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               SQL.query(session, "SELECT count(*) FROM \"#{prefix}\".\"#{child}\"", [])

      assert scalar!(
               session,
               "SELECT count(*) FROM \"#{prefix}\".\"ash_onetime_response_payloads\"",
               []
             ) == 1

      stop_repo(session)
    end

    tier1_takedown(tier1)
  end

  # ------------------------------------------------------------------
  # Tier 2 — the owner-savepoint matrix
  # ------------------------------------------------------------------

  describe "owner-driven prune" do
    @tag @rls_prune_tier
    test "an empty partition drops and an occupied one survives, under benign FORCE RLS" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])
      occupied_partition = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied_partition, "tenant-b", ~D[2026-08-15])

      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)

      refute partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, occupied_partition)
      assert force_flagged?(prefix, occupied_partition)

      tenant_b = start_tenant_repo(app_url(), "tenant-b")

      assert scalar!(
               tenant_b,
               "SELECT count(*) FROM #{prefix}.\"ash_onetime_response_payloads\"",
               []
             ) ==
               1

      stop_repo(tenant_b)
    end

    @tag @rls_prune_tier
    test "restrictive tenant policies keep the occupied partition and drop the empty sibling" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])
      occupied_partition = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied_partition, "tenant-b", ~D[2026-08-15])

      # A RESTRICTIVE tenant policy is ANDed into every count. The prune
      # savepoint counts as the owner of an un-FORCEd relation, which is exempt
      # from row security before any policy is consulted. Tenant visibility
      # cannot conceal an occupied partition from that count.
      for table <-
            [
              "ash_onetime_idempotency_claims",
              "ash_onetime_response_payloads",
              occupied_partition
            ] do
        query!(
          substrate.owner_repo,
          """
          CREATE POLICY tenant_hard ON "#{prefix}"."#{table}"
          AS RESTRICTIVE TO #{substrate.app_role}
          USING (logical_partition = current_setting('#{@tenant_setting}', true))
          """,
          []
        )
      end

      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)

      refute partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, occupied_partition)
      assert force_flagged?(prefix, occupied_partition)
    end

    @tag @rls_prune_tier
    test "a child with no permissive policy for anyone still decides by row count" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])
      occupied_partition = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied_partition, "tenant-b", ~D[2026-08-15])

      # The default-deny shape that made the old catalog guard read "empty":
      # the occupied child carries RLS but no policy at all.
      query!(
        substrate.owner_repo,
        "DROP POLICY tenant_isolation ON \"#{prefix}\".\"#{occupied_partition}\"",
        []
      )

      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)

      refute partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, occupied_partition)
      assert force_flagged?(prefix, occupied_partition)
    end

    @tag @rls_prune_tier
    test "a sub-partitioned child refuses the step before its plain sibling is touched" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])
      nested = partition_name(~D[2026-08-01])

      # Replace the plain August child with a sub-partitioned one holding
      # tenant B's row in a leaf. relkind 'p' must refuse (pg_relation_size
      # style emptiness shortcuts would read it as empty; FDW children would
      # count through a foreign server).
      query!(
        substrate.owner_repo,
        "DROP TABLE \"#{prefix}\".\"#{nested}\"",
        []
      )

      query!(
        substrate.owner_repo,
        """
        CREATE TABLE "#{prefix}"."#{nested}"
        PARTITION OF "#{prefix}"."ash_onetime_response_payloads"
        FOR VALUES FROM ('2026-08-01') TO ('2026-09-01') PARTITION BY LIST (logical_partition)
        """,
        []
      )

      query!(
        substrate.owner_repo,
        """
        CREATE TABLE "#{prefix}"."#{nested}_b" PARTITION OF "#{prefix}"."#{nested}"
        FOR VALUES IN ('tenant-b')
        """,
        []
      )

      insert_payload!(prefix, "#{nested}_b", "tenant-b", ~D[2026-08-15])

      put_repo(substrate.owner_repo)

      assert_raise Postgrex.Error, ~r/untrusted_dependency/, fn ->
        prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
      end

      Repo.put_dynamic_repo(Repo)

      assert partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, nested)

      tenant_b = start_tenant_repo(app_url(), "tenant-b")

      assert {:error, %Postgrex.Error{postgres: %{pg_code: "42501"}}} =
               SQL.query(tenant_b, "SELECT count(*) FROM #{prefix}.\"#{nested}_b\"", [])

      assert scalar!(tenant_b, "SELECT count(*) FROM #{prefix}.ash_onetime_response_payloads", []) ==
               1

      stop_repo(tenant_b)
    end

    @tag @rls_prune_tier
    @tag rls_prune_foreign_child_mutation: true
    test "a real foreign child is refused before its remote RLS-filtered count" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      child = partition_name(~D[2026-08-01])
      server = "#{prefix}_remote"
      assert %{superuser?: false, bypassrls?: false} = role_privileges(substrate.app_repo)

      # Same real PostgreSQL server over TCP, authenticated as the separate
      # app role. Its forced remote RLS hides the authoritative payload row.
      query!(Repo, "CREATE EXTENSION IF NOT EXISTS postgres_fdw")

      query!(
        Repo,
        "CREATE TABLE #{prefix}.remote_payloads (logical_partition text, partition_date date, claim_id uuid, encoded_response bytea)"
      )

      query!(
        Repo,
        "INSERT INTO #{prefix}.remote_payloads VALUES ('tenant-b', '2026-08-15', $1::uuid, $2)",
        [Ecto.UUID.dump!(Ecto.UUID.generate()), <<1>>]
      )

      query!(Repo, "ALTER TABLE #{prefix}.remote_payloads ENABLE ROW LEVEL SECURITY")
      query!(Repo, "ALTER TABLE #{prefix}.remote_payloads FORCE ROW LEVEL SECURITY")

      query!(
        Repo,
        "CREATE POLICY remote_deny ON #{prefix}.remote_payloads FOR SELECT USING (false)"
      )

      query!(Repo, "GRANT SELECT ON #{prefix}.remote_payloads TO #{substrate.app_role}")

      server_port = scalar!(Repo, "SHOW port", [])

      query!(
        Repo,
        "CREATE SERVER #{server} FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host '127.0.0.1', port #{quote_literal(server_port)}, dbname '#{database_name()}')"
      )

      on_exit(fn ->
        _ = SQL.query(Repo, "DROP SERVER IF EXISTS #{server} CASCADE", [])
      end)

      query!(Repo, "GRANT USAGE ON FOREIGN SERVER #{server} TO #{substrate.owner_role}")

      [app_role, encoded_password] =
        app_url() |> URI.parse() |> Map.fetch!(:userinfo) |> String.split(":", parts: 2)

      password = URI.decode_www_form(encoded_password)
      # The only SQL carrying a generated credential is never logged or
      # included in a failing assertion/exception.
      mapping =
        "CREATE USER MAPPING FOR #{substrate.owner_role} SERVER #{server} OPTIONS (user #{quote_literal(app_role)}, password #{quote_literal(password)}, password_required 'false')"

      # CI can use loopback trust, where the server never requests a password.
      # Only the superuser bootstrap may set password_required=false; the
      # actual connection and every prune query still use the unprivileged roles.
      case SQL.query(Repo, mapping, [], log: false) do
        {:ok, _} -> :ok
        {:error, _} -> flunk("could not create the real FDW user mapping")
      end

      put_repo(substrate.owner_repo)
      query!(Repo, "DROP TABLE #{prefix}.#{child}")
      # PostgreSQL forbids foreign partitions under a primary key. Exercise
      # the supported consumer DDL shape without that local constraint.
      query!(
        Repo,
        "ALTER TABLE #{prefix}.ash_onetime_response_payloads DROP CONSTRAINT ash_onetime_response_payloads_pkey"
      )

      query!(
        Repo,
        "CREATE FOREIGN TABLE #{prefix}.#{child} PARTITION OF #{prefix}.ash_onetime_response_payloads FOR VALUES FROM ('2026-08-01') TO ('2026-09-01') SERVER #{server} OPTIONS (schema_name '#{prefix}', table_name 'remote_payloads')"
      )

      assert scalar!(Repo, "SELECT pg_catalog.count(*) FROM #{prefix}.#{child}", []) == 0

      assert_raise Postgrex.Error, ~r/untrusted_dependency/, fn ->
        prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
      end

      Repo.put_dynamic_repo(Repo)
      assert partition_exists?(prefix, child)
      assert scalar!(Repo, "SELECT pg_catalog.count(*) FROM #{prefix}.remote_payloads", []) == 1
    end

    @tag @rls_prune_tier
    test "a non-owner maintenance driver drops empty partitions and still deletes claims" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])
      occupied_partition = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied_partition, "tenant-b", ~D[2026-08-15])
      insert_completed_claim!(prefix, "tenant-a", ~D[2026-08-10])

      app = start_tenant_repo(app_url(), "tenant-a")
      put_repo(app)

      result = Postgres.cleanup(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)

      # Not the owner: both partitions are kept with a reason and — the F2
      # fix — the run succeeds and the eligible claim is gone.
      assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} = result
      refute partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, occupied_partition)

      assert scalar!(app, "SELECT count(*) FROM #{prefix}.\"ash_onetime_idempotency_claims\"", []) ==
               0

      stop_repo(app)
    end

    @tag @rls_prune_tier
    @tag rls_error_to_kept_mutation: true
    test "an event trigger blocking ALTER TABLE keeps partitions and fails nothing" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      empty_partition = partition_name(~D[2026-09-01])

      query!(
        Repo,
        """
        CREATE FUNCTION "#{prefix}".block_ddl() RETURNS event_trigger
        LANGUAGE plpgsql AS $b$ BEGIN RAISE EXCEPTION 'DDL blocked'; END $b$
        """,
        []
      )

      query!(
        Repo,
        """
        CREATE EVENT TRIGGER ash_onetime_test_no_alter ON ddl_command_start
        WHEN TAG IN ('ALTER TABLE') EXECUTE FUNCTION "#{prefix}".block_ddl()
        """,
        []
      )

      on_exit(fn ->
        _ = SQL.query(Repo, "DROP EVENT TRIGGER IF EXISTS ash_onetime_test_no_alter", [])
        :ok
      end)

      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 0, payload_partitions_kept: 2}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)

      assert partition_exists?(prefix, empty_partition)
      assert partition_exists?(prefix, partition_name(~D[2026-08-01]))
      assert force_flagged?(prefix, empty_partition)
    end

    @tag @rls_prune_tier
    @tag rls_prune_force_gate_mutation: true
    @tag rls_review: true
    test "a DDL hook reapplying FORCE is refused explicitly and preserves hidden payloads" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      occupied = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied, "tenant-b", ~D[2026-08-15])

      install_ddl_hook!(prefix, """
      IF NOT (SELECT relforcerowsecurity FROM pg_catalog.pg_class WHERE oid = cmd.objid) THEN
        EXECUTE pg_catalog.format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', cmd.objid::regclass);
      END IF;
      """)

      put_repo(substrate.owner_repo)
      result = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
      assert {:ok, %{payload_partitions_refused: %{force_reapplied: 2}}} = result
      Repo.put_dynamic_repo(Repo)
      assert partition_exists?(prefix, occupied)
      assert force_flagged?(prefix, occupied)
      assert scalar!(Repo, "SELECT pg_catalog.count(*) FROM #{prefix}.#{occupied}", []) == 1
    end

    @tag @rls_prune_tier
    @tag rls_prune_guc_mutation: true
    @tag rls_review: true
    test "row_security is off before NO FORCE and both caller GUCs are restored" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      # A real consumer DDL hook observes the GUC at the vulnerability boundary.
      # This pins the second defense independently of the explicit FORCE gate.
      install_ddl_hook!(prefix, """
      IF pg_catalog.current_setting('row_security') <> 'off' THEN
        RAISE EXCEPTION 'prune must arm row_security before ALTER';
      END IF;
      """)

      put_repo(substrate.owner_repo)

      assert {:ok, :checked} =
               Repo.transaction(fn ->
                 query!(Repo, "SET LOCAL lock_timeout = '7s'")
                 query!(Repo, "SET LOCAL row_security = on")

                 assert scalar!(Repo, "SELECT pg_catalog.current_setting('lock_timeout')", []) ==
                          "7s"

                 assert {:ok, %{payload_partitions: 2}} =
                          prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

                 assert scalar!(Repo, "SELECT pg_catalog.current_setting('row_security')", []) ==
                          "on"

                 assert scalar!(Repo, "SELECT pg_catalog.current_setting('lock_timeout')", []) ==
                          "7s"

                 :checked
               end)
    end

    @tag @rls_prune_tier
    @tag rls_prune_preprobe_mutation: true
    test "an occupied month keeps no payload lock while a parent reader runs" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      occupied = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied, "tenant-b", ~D[2026-08-15])
      holder = hold_reader!(substrate.owner_repo, prefix)
      put_repo(substrate.owner_repo)

      assert {:ok, :checked} =
               Repo.transaction(fn ->
                 query!(Repo, "SET LOCAL row_security = on")
                 query!(Repo, "SET LOCAL lock_timeout = '7s'")

                 # Equality, not a match: the occupied month is kept without a refusal.
                 assert {:ok, counts} = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 1)

                 assert counts == %{
                          payload_partitions: 0,
                          payload_partitions_kept: 1,
                          payload_partitions_refused: %{}
                        }

                 assert scalar!(Repo, "SELECT current_setting('row_security')", []) == "on"
                 assert scalar!(Repo, "SELECT current_setting('lock_timeout')", []) == "7s"
                 assert force_flagged?(prefix, occupied)

                 assert scalar!(
                          Repo,
                          """
                          SELECT count(*) FROM pg_locks
                          WHERE pid = pg_backend_pid() AND granted AND locktype = 'relation'
                            AND relation IN ($1::text::regclass, $2::text::regclass)
                          """,
                          [payload_relation(prefix), ~s("#{prefix}".#{occupied})]
                        ) == 0

                 :checked
               end)

      release_reader!(holder)
    end

    @tag @rls_prune_tier
    @tag rls_prune_gate_mutation: true
    @tag rls_review: true
    test "a persistent parent holder halts prune without queuing a parent lock" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      put_prune_budget(3_000)
      holder = hold_reader!(substrate.owner_repo, prefix)

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          Repo.transaction(fn ->
            query!(Repo, "SET LOCAL idle_in_transaction_session_timeout = '200ms'")
            prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
          end)
        end)

      assert observe_phase(prefix, task, "prune") == :sleeping
      assert {result, false} = watch_waiter(task, payload_relation(prefix))
      release_reader!(holder)

      assert {:ok,
              {:ok,
               %{
                 payload_partitions: 0,
                 payload_partitions_kept: 1,
                 payload_partitions_refused: %{lock_unavailable: 1}
               }}} = result

      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 2}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
    end

    @tag @rls_prune_tier
    test "a caller without routine access refuses before waiting on a holder" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      holder = hold_reader!(substrate.owner_repo, prefix)

      task =
        start_maintenance!(Repo, fn ->
          routine = ~s("#{Postgres.routine_schema(prefix)}".ash_onetime_prune_payload_partitions)

          Repo.transaction(fn ->
            query!(Repo, "SET LOCAL ROLE pg_read_all_data")
            SQL.query(Repo, "SELECT #{routine}(4,5000)", [], mode: :savepoint)
          end)
        end)

      assert {:ok, {:error, %Postgrex.Error{postgres: %{pg_code: "42501"}}}} =
               Task.await(task, 1_500)

      release_reader!(holder)
    end

    @tag @rls_prune_tier
    @tag rls_prune_gate_cancel_mutation: true
    test "an interrupted sample is a transient prune refusal" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      holder = hold_reader!(substrate.owner_repo, prefix)

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          routine = ~s("#{Postgres.routine_schema(prefix)}".ash_onetime_prune_payload_partitions)

          Repo.transaction(fn ->
            query!(Repo, "SET LOCAL statement_timeout = '1500ms'")

            SQL.query(Repo.get_dynamic_repo(), "SELECT #{routine}(4,5000)", [], mode: :savepoint)
          end)
        end)

      assert observe_phase(prefix, task, "prune") == :sleeping
      assert {result, false} = watch_waiter(task, payload_relation(prefix))
      release_reader!(holder)

      assert {:ok, {:ok, %{rows: [[%{"refusals" => %{"lock_unavailable" => 1}}]]}}} = result
    end

    @tag @rls_prune_tier
    @tag rls_prune_gate_identity_mutation: true
    @tag rls_prune_busy_probe_mutation: true
    test "distinct transactions on the same reader backend let an empty month drop" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      put_prune_budget(5_000)
      repo = start_tenant_repo(owner_url(), "tenant-a")
      reader = hold_reader!(repo, prefix, :whole_tree, transactions: 2)
      bridge = start_reader!(repo, prefix, :whole_tree, [])

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          prune_counts!(Postgres.for_repo(Repo, prefix), 100, 1)
        end)

      assert observe_phase(prefix, task, "prune") == :sleeping
      advance_reader!(reader, bridge)

      assert observe_phase(prefix, task, "prune", :parent_wait) == :queued
      release_reader!(reader)

      assert {:ok, %{payload_partitions: 1, payload_partitions_refused: %{}}} =
               Task.await(task, :infinity)
    end

    @tag @rls_prune_tier
    @tag rls_prune_default_mutation: true
    @tag rls_review: true
    test "a DEFAULT holder arriving during the observation window never queues the drop" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      reader = hold_reader!(substrate.owner_repo, prefix)
      default_repo = start_tenant_repo(owner_url(), "tenant-b")
      default = start_reader!(default_repo, prefix, :default, [])

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
        end)

      assert observe_phase(prefix, task, "prune") == :sleeping
      lock_reader!(default)
      release_reader!(reader)

      assert {result, false} = watch_waiter(task, payload_relation(prefix, :default))
      release_reader!(default)

      assert {:ok, %{payload_partitions: 0, payload_partitions_refused: %{lock_unavailable: 2}}} =
               result
    end

    @tag @rls_prune_tier
    @tag rls_prune_lock_mutation: true
    @tag rls_prune_budget_mutation: true
    @tag rls_review: true
    test "a late parent holder gets only the remaining half budget" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      put_prune_budget(3_000)
      repo = start_tenant_repo(owner_url(), "tenant-a")
      first = hold_reader!(repo, prefix)
      second = start_reader!(repo, prefix, :parent, [])

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
        end)

      assert observe_phase(prefix, task, "prune") == :sleeping
      observed_at = System.monotonic_time(:millisecond)
      lock_reader!(second)
      release_reader!(first)

      assert observe_phase(prefix, task, "prune", :parent_wait) == :queued
      assert exclusive_child_locks(prefix) == 0

      remaining = max(0, observed_at + 3_750 - System.monotonic_time(:millisecond))
      assert {:ok, {:ok, counts}} = Task.yield(task, remaining)
      assert %{payload_partitions: 0, payload_partitions_refused: %{lock_unavailable: 1}} = counts
      release_reader!(second)
    end

    @tag @rls_prune_tier
    @tag payload_partition_lock_mutation: true
    test "a busy child is refused promptly and an empty sibling still drops" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      child = partition_name(~D[2026-08-01])
      holder = hold_reader!(substrate.owner_repo, prefix, child)
      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions: 1, payload_partitions_refused: %{lock_unavailable: 1}}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      release_reader!(holder)
    end

    @tag @rls_prune_tier
    @tag payload_partition_mutation: true
    test "prune keeps a partition at the exact database date boundary" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      put_repo(substrate.owner_repo)
      today = scalar!(Repo, "SELECT current_date", [])
      yesterday = Date.add(today, -1)

      if Date.beginning_of_month(yesterday) == Date.beginning_of_month(today) do
        query!(Repo, "DROP TABLE #{payload_relation(prefix, partition_name(today))}")
      end

      boundary = create_partition!(substrate.owner_repo, prefix, yesterday, today)

      assert {:ok, %{payload_partitions: 2, payload_partitions_kept: 0}} =
               prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      assert partition_exists?(prefix, boundary)
    end

    @tag @rls_prune_tier
    @tag rls_roll_probe_rollback_mutation: true
    test "a fully covered roll keeps no DEFAULT lock while a parent reader runs" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      reader = hold_reader!(substrate.owner_repo, prefix)

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          Repo.transaction(fn ->
            routine = ~s("#{Postgres.routine_schema(prefix)}".ash_onetime_roll_payload_partitions)
            assert scalar!(Repo, "SELECT #{routine}(1)", []) == 0

            scalar!(
              Repo,
              """
              SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid()
              AND relation=$1::text::regclass AND granted
              """,
              [payload_relation(prefix, :default)]
            )
          end)
        end)

      assert {:ok, 0} = Task.await(task, 6_000)
      release_reader!(reader)
    end

    @tag @rls_prune_tier
    @tag rls_roll_gate_mutation: true
    test "roll refuses a persistent DEFAULT holder without queuing the parent and then resumes" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      holder = hold_reader!(substrate.owner_repo, prefix, :default)

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 24)
        end)

      assert observe_phase(prefix, task, "roll") == :sleeping
      assert {result, false} = watch_waiter(task, payload_relation(prefix))
      release_reader!(holder)

      assert %Result{
               reason: :lock_unavailable,
               admission_dispatch: :sent,
               transaction: :rolled_back
             } = result

      put_repo(substrate.owner_repo)

      assert {:ok, %{partitions_created: count}} =
               Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 24)

      assert count > 0
    end

    @tag @rls_prune_tier
    test "roll creates forward coverage after a reader transaction changes" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      repo = start_tenant_repo(owner_url(), "tenant-a")
      reader = hold_reader!(repo, prefix, :whole_tree, transactions: 2)
      bridge = start_reader!(repo, prefix, :whole_tree, [])

      task =
        start_maintenance!(substrate.owner_repo, fn ->
          Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 24)
        end)

      assert observe_phase(prefix, task, "roll") == :sleeping
      advance_reader!(reader, bridge)

      assert observe_phase(prefix, task, "roll", :parent_wait) == :queued
      release_reader!(reader)

      assert {:ok, %{partitions_created: count}} = Task.await(task, :infinity)
      assert count > 0
    end

    @tag @rls_prune_tier
    @tag rls_review: true
    @tag rls_prune_single_pruner_mutation: true
    test "overlapping cleanups on one payload parent neither deadlock nor double-prune" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      parent = self()
      owner_a = start_tenant_repo(owner_url(), "tenant-a")
      owner_b = start_tenant_repo(app_url(), "tenant-b")

      # Each holds the parent's RowExclusive (as claim deletion does) before
      # either prunes. B names the schema through search_path with prefix nil,
      # so the single-pruner key must follow the table, not the prefix option.
      cleanup = fn repo, target_prefix, setup_sql ->
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)

          try do
            Repo.transaction(fn ->
              Enum.each(setup_sql, &query!(repo, &1))
              query!(repo, "DELETE FROM #{prefix}.ash_onetime_response_payloads WHERE false")
              send(parent, {:row_locked, self()})

              receive do
                :go -> :ok
              end

              prune_counts!(Postgres.for_repo(Repo, target_prefix), 100, 4)
            end)
          rescue
            error in Postgrex.Error -> {:error, error}
          end
        end)
      end

      task_a = cleanup.(owner_a, prefix, [])
      task_b = cleanup.(owner_b, nil, [~s{SET LOCAL search_path = "#{prefix}"}])
      pid_a = task_a.pid
      pid_b = task_b.pid
      assert_receive {:row_locked, ^pid_a}, 2_000
      assert_receive {:row_locked, ^pid_b}, 2_000
      send(task_a.pid, :go)
      send(task_b.pid, :go)

      results = [Task.await(task_a, 10_000), Task.await(task_b, 10_000)]
      assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))
      [{:ok, {:ok, a}}, {:ok, {:ok, b}}] = results
      assert {a.payload_partitions_refused, b.payload_partitions_refused} == {%{}, %{}}
      assert Enum.sort([a.payload_partitions, b.payload_partitions]) == [0, 2]
      Repo.put_dynamic_repo(Repo)
      refute partition_exists?(prefix, partition_name(~D[2026-08-01]))
      refute partition_exists?(prefix, partition_name(~D[2026-09-01]))
    end

    @tag @rls_prune_tier
    @tag rls_prune_catalog_count_mutation: true
    @tag rls_review: true
    test "the prune count ignores a consumer aggregate earlier in search_path" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      occupied = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied, "tenant-b", ~D[2026-08-15])
      put_repo(substrate.owner_repo)

      query!(
        Repo,
        "CREATE FUNCTION #{prefix}.zero_count(bigint) RETURNS bigint LANGUAGE sql IMMUTABLE AS 'SELECT 0::bigint'"
      )

      query!(
        Repo,
        "CREATE AGGREGATE #{prefix}.count(*) (SFUNC = #{prefix}.zero_count, STYPE = bigint, INITCOND = '0')"
      )

      assert {:ok, :checked} =
               Repo.transaction(fn ->
                 query!(Repo, "SET LOCAL search_path = #{prefix}, pg_catalog")
                 query!(Repo, "ALTER TABLE #{prefix}.#{occupied} NO FORCE ROW LEVEL SECURITY")

                 assert scalar!(Repo, "SELECT pg_catalog.current_setting('search_path')", []) ==
                          "#{prefix}, pg_catalog"

                 assert scalar!(Repo, "SELECT #{prefix}.count(*) FROM #{prefix}.#{occupied}", []) ==
                          0

                 assert scalar!(Repo, "SELECT count(*) FROM #{prefix}.#{occupied}", []) == 0

                 assert scalar!(Repo, "SELECT pg_catalog.count(*) FROM #{prefix}.#{occupied}", []) ==
                          1

                 query!(Repo, "ALTER TABLE #{prefix}.#{occupied} FORCE ROW LEVEL SECURITY")
                 result = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)
                 assert {:ok, %{payload_partitions: 1, payload_partitions_kept: 1}} = result
                 :checked
               end)

      Repo.put_dynamic_repo(Repo)
      assert partition_exists?(prefix, occupied)
    end

    @tag @rls_prune_tier
    @tag rls_review: true
    @tag rls_prune_refusal_telemetry_mutation: true
    test "occupied partitions emit no refusal event and a non-owner reports refusals" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))
      insert_payload!(prefix, partition_name(~D[2026-08-01]), "tenant-b", ~D[2026-08-15])
      handler = "prune-refusals-#{prefix}"

      :ok =
        :telemetry.attach(
          handler,
          [:ash_onetime, :cleanup],
          fn _, measurements, metadata, pid ->
            send(pid, {:cleanup_event, measurements, metadata})
          end,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      put_repo(substrate.owner_repo)

      assert {:ok, %{payload_partitions_kept: 1, payload_partitions_refused: %{}}} =
               AshOnetime.Store.cleanup(Postgres.for_repo(Repo, prefix), 100, 4)

      refute_receive {:cleanup_event, _, %{result_class: :partitions_kept}}
      Repo.put_dynamic_repo(substrate.app_repo)
      result = AshOnetime.Store.cleanup(Postgres.for_repo(Repo, prefix), 100, 4)
      assert {:ok, %{payload_partitions_kept: 1, payload_partitions_refused: %{}}} = result
      refute_receive {:cleanup_event, _, %{result_class: :partitions_kept}}
    end

    @tag @rls_prune_tier
    test "an insert committed while the prune waits is counted, not dropped" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      occupied_partition = partition_name(~D[2026-08-01])
      insert_payload!(prefix, occupied_partition, "tenant-b", ~D[2026-08-15])

      # The racer targets the EMPTY September sibling — the discriminating
      # shape: if the lock-and-count ordering were broken, the count would
      # read zero while the insert is in flight and the DROP would destroy
      # the committed row. With the lock, the commit lands first, the fresh
      # count sees it, and the partition is kept with the row intact.
      empty_partition = partition_name(~D[2026-09-01])
      racer = start_tenant_repo(app_url(), "tenant-c")

      racer_task =
        Task.async(fn ->
          # The insert runs through the parent (the store's only write path)
          # and holds its transaction open. The query addresses the repo PID
          # explicitly — the same shape the store's dispatched queries use,
          # so it joins the racer's transaction connection.
          previous = Repo.get_dynamic_repo()
          Repo.put_dynamic_repo(racer)

          result =
            Repo.transaction(fn ->
              query!(
                racer,
                "INSERT INTO \"#{prefix}\".\"ash_onetime_response_payloads\" VALUES ($1, $2, $3::uuid, $4)",
                ["tenant-c", ~D[2026-09-20], Ecto.UUID.dump!(Ecto.UUID.generate()), <<0, 1>>]
              )

              Process.sleep(600)
            end)

          Repo.put_dynamic_repo(previous)
          result
        end)

      Process.sleep(150)

      put_repo(substrate.owner_repo)

      result = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 4)

      Repo.put_dynamic_repo(Repo)
      {:ok, _} = Task.await(racer_task, 5_000)

      assert {:ok, %{payload_partitions: 0, payload_partitions_kept: 2}} = result
      assert partition_exists?(prefix, occupied_partition)
      assert partition_exists?(prefix, empty_partition)
      assert scalar!(Repo, "SELECT count(*) FROM #{prefix}.\"#{empty_partition}\"", []) == 1

      stop_repo(racer)
    end

    @tag @rls_prune_tier
    test "a default-privileged runtime role cannot read a rolled child directly" do
      substrate = rls_substrate!()
      %{prefix: prefix} = install_rls_store!(install_context(substrate))

      put_repo(substrate.owner_repo)

      # The runtime role gets schema USAGE and parent SELECT for normal traffic.
      # The owner also grants default SELECT on future tables. Those default
      # privileges bind to the grantor, so every child the owner creates receives
      # the runtime grant. Children can then be queried directly by name.
      # Without child policies this exposes rows across tenants even when
      # parent queries are scoped.
      query!(Repo, ~s{GRANT USAGE ON SCHEMA "#{prefix}" TO #{substrate.app_role}}, [])

      for table <- ["ash_onetime_idempotency_claims", "ash_onetime_response_payloads"] do
        query!(Repo, ~s{GRANT SELECT ON "#{prefix}"."#{table}" TO #{substrate.app_role}}, [])
      end

      query!(
        substrate.owner_repo,
        ~s{ALTER DEFAULT PRIVILEGES IN SCHEMA "#{prefix}" GRANT SELECT ON TABLES TO #{substrate.app_role}},
        []
      )

      {:ok, _} = Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 15)

      Repo.put_dynamic_repo(Repo)

      child = partition_name(shift_months(Date.beginning_of_month(Date.utc_today()), 14))
      assert partition_exists?(prefix, child)

      tenant_a = start_tenant_repo(app_url(), "tenant-a")
      tenant_b = start_tenant_repo(app_url(), "tenant-b")

      for tenant <- [tenant_a, tenant_b] do
        query!(
          tenant,
          "INSERT INTO \"#{prefix}\".\"ash_onetime_response_payloads\" VALUES ($1, $2, $3::uuid, $4)",
          [
            if(tenant == tenant_a, do: "tenant-a", else: "tenant-b"),
            shift_months(Date.utc_today(), 14),
            Ecto.UUID.dump!(Ecto.UUID.generate()),
            <<0, 1>>
          ]
        )
      end

      # Direct, by-name reads of the child: each runtime session sees exactly
      # its own tenant's rows. The superuser (unfiltered by policy) sees both.
      for tenant <- [tenant_a, tenant_b] do
        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 SQL.query(tenant, "SELECT count(*) FROM \"#{prefix}\".\"#{child}\"", [])

        assert scalar!(
                 tenant,
                 "SELECT count(*) FROM \"#{prefix}\".\"ash_onetime_response_payloads\"",
                 []
               ) == 1
      end

      assert scalar!(Repo, "SELECT count(*) FROM \"#{prefix}\".\"#{child}\"", []) == 2

      stop_repo(tenant_a)
      stop_repo(tenant_b)
    end
  end

  # Guard probes address the definer prune directly. Cleanup and prune are
  # distinct maintenance steps and commit their success records separately.
  defp prune_counts!(target, _batch, limit) do
    budget = Application.get_env(:ash_onetime, :partition_prune_lock_timeout_ms, 2_000)

    parent =
      if target.prefix,
        do: ~s|"#{target.prefix}".ash_onetime_response_payloads|,
        else: "ash_onetime_response_payloads"

    [[schema]] =
      SQL.query!(
        target.dynamic_repo,
        "SELECT n.nspname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace WHERE c.oid=pg_catalog.to_regclass($1::text)",
        [parent]
      ).rows

    function = ~s|"#{Postgres.routine_schema(schema)}".ash_onetime_prune_payload_partitions|

    result =
      SQL.query!(target.dynamic_repo, "SELECT #{function}($1::integer,$2::integer)", [
        limit,
        budget
      ])

    [[report]] = result.rows

    {:ok,
     %{
       payload_partitions: report["dropped"],
       payload_partitions_kept: report["kept"],
       payload_partitions_refused:
         Map.new(report["refusals"], fn {reason, count} ->
           {String.to_existing_atom(reason), count}
         end)
     }}
  end

  defp install_ddl_hook!(prefix, body) do
    query!(Repo, """
    CREATE FUNCTION "#{prefix}".prune_hook() RETURNS event_trigger LANGUAGE plpgsql AS $hook$
    DECLARE cmd record;
    BEGIN
      FOR cmd IN SELECT * FROM pg_catalog.pg_event_trigger_ddl_commands() LOOP
        IF cmd.schema_name = '#{prefix}' AND cmd.object_type = 'table' THEN
          #{body}
        END IF;
      END LOOP;
    END $hook$
    """)

    query!(
      Repo,
      "CREATE EVENT TRIGGER ash_onetime_test_prune_hook ON ddl_command_end WHEN TAG IN ('ALTER TABLE') EXECUTE FUNCTION #{prefix}.prune_hook()"
    )

    on_exit(fn ->
      Repo.put_dynamic_repo(Repo)
      _ = SQL.query(Repo, "DROP EVENT TRIGGER IF EXISTS ash_onetime_test_prune_hook", [])
    end)
  end

  defp put_prune_budget(milliseconds) do
    previous = Application.get_env(:ash_onetime, :partition_prune_lock_timeout_ms)
    Application.put_env(:ash_onetime, :partition_prune_lock_timeout_ms, milliseconds)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_onetime, :partition_prune_lock_timeout_ms, previous),
        else: Application.delete_env(:ash_onetime, :partition_prune_lock_timeout_ms)
    end)
  end

  defp payload_relation(prefix, relation \\ :parent)
  defp payload_relation(prefix, :parent), do: ~s("#{prefix}".ash_onetime_response_payloads)

  defp payload_relation(prefix, :default),
    do: ~s("#{prefix}".ash_onetime_response_payloads_default)

  defp payload_relation(prefix, child), do: ~s("#{prefix}"."#{child}")

  defp hold_reader!(repo, prefix, relation \\ :parent, options \\ []) do
    repo
    |> start_reader!(prefix, relation, options)
    |> lock_reader!()
  end

  defp start_reader!(repo, prefix, relation, options) do
    test = self()

    table =
      case relation do
        :whole_tree -> payload_relation(prefix)
        relation -> "ONLY " <> payload_relation(prefix, relation)
      end

    task =
      start_maintenance!(repo, fn ->
        Repo.checkout(fn -> run_reader(test, repo, table, options) end)
      end)

    on_exit(fn -> send(task.pid, :release) end)

    pid = task.pid
    assert_receive {:reader_ready, ^pid}, 2_000
    task
  end

  defp run_reader(test, repo, table, options) do
    send(test, {:reader_ready, self()})

    receive do
      :read ->
        for _ <- 1..Keyword.get(options, :transactions, 1) do
          {:ok, :ok} = Repo.transaction(fn -> hold_reader_lock(test, repo, table) end)
        end

      :release ->
        :ok
    end
  end

  defp hold_reader_lock(test, repo, table) do
    query!(repo, "LOCK TABLE #{table} IN ACCESS SHARE MODE")
    send(test, {:reader_held, self()})

    receive do
      :release -> :ok
    end
  end

  defp lock_reader!(task) do
    pid = task.pid
    send(pid, :read)
    assert_receive {:reader_held, ^pid}, 2_000
    task
  end

  defp advance_reader!(reader, bridge) do
    lock_reader!(bridge)
    send(reader.pid, :release)
    pid = reader.pid
    assert_receive {:reader_held, ^pid}, 1_000
    release_reader!(bridge)
  end

  defp release_reader!(task) do
    send(task.pid, :release)
    Task.await(task, 2_000)
  end

  defp start_maintenance!(repo, callback) do
    Task.async(fn ->
      Repo.put_dynamic_repo(repo)
      callback.()
    end)
  end

  defp observe_phase(prefix, task, step, phase \\ :gate, attempts \\ 800)
  defp observe_phase(_prefix, _task, _step, _phase, 0), do: :unobserved

  defp observe_phase(prefix, task, step, phase, attempts) do
    [[sleeping?, queued?]] =
      query!(
        Repo,
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_stat_activity
          WHERE strpos(replace(query, '"', ''), $1) > 0
            AND wait_event = 'PgSleep' AND state = 'active'
        ), EXISTS (
          SELECT 1 FROM pg_locks WHERE relation = $2::text::regclass
          AND mode = 'AccessExclusiveLock' AND NOT granted
        )
        """,
        [
          "#{Postgres.routine_schema(prefix)}.ash_onetime_#{step}_payload_partitions",
          payload_relation(prefix)
        ]
      ).rows

    cond do
      queued? ->
        :queued

      phase == :gate and sleeping? ->
        :sleeping

      not Process.alive?(task.pid) ->
        :finished

      true ->
        Process.sleep(5)
        observe_phase(prefix, task, step, phase, attempts - 1)
    end
  end

  defp watch_waiter(task, relation, waited? \\ false, attempts \\ 600)

  defp watch_waiter(_task, _relation, _waited?, 0), do: flunk("maintenance did not finish")

  defp watch_waiter(task, relation, waited?, attempts) do
    waiting? =
      scalar!(
        Repo,
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks
          WHERE relation = $1::text::regclass AND mode = 'AccessExclusiveLock' AND NOT granted
        )
        """,
        [relation]
      )

    case Task.yield(task, 10) do
      {:ok, result} -> {result, waiting? or waited?}
      nil -> watch_waiter(task, relation, waiting? or waited?, attempts - 1)
    end
  end

  defp exclusive_child_locks(prefix) do
    scalar!(
      Repo,
      """
      SELECT count(*) FROM pg_locks l JOIN pg_inherits i ON i.inhrelid = l.relation
      WHERE i.inhparent = $1::text::regclass AND l.granted AND l.mode = 'AccessExclusiveLock'
      """,
      [payload_relation(prefix)]
    )
  end

  # ------------------------------------------------------------------
  # Substrate helpers
  # ------------------------------------------------------------------

  defp database_url do
    Application.fetch_env!(:ash_onetime, Repo)[:url]
  end

  defp database_name do
    database_url() |> URI.parse() |> Map.fetch!(:path) |> String.trim_leading("/")
  end

  defp rls_substrate! do
    privileges = role_privileges()

    unless privileges.superuser? do
      flunk(
        "ASH_ONETIME_RLS_PRUNE_TESTS=1 needs a superuser bootstrap for DDL hooks/FDW; " <>
          "the prune itself runs as a NOSUPERUSER NOBYPASSRLS CREATEROLE owner " <>
          "(CI, or an ephemeral area run with DATABASE_URL pointed at it for the command)"
      )
    end

    case bootstrap_rls_substrate() do
      {:ok, substrate} -> substrate
    end
  end

  defp bootstrap_rls_substrate do
    unique = System.unique_integer([:positive])
    owner_role = "ash_onetime_rls_owner_#{unique}"
    app_role = "ash_onetime_rls_app_#{unique}"
    owner_password = random_password()
    app_password = random_password()
    url = database_url()

    # Leftovers from an aborted run would break the not-exists creation (and
    # a role owning functions cannot be dropped); the privileged connection
    # owns this substrate and clears both.

    query!(
      Repo,
      "CREATE ROLE #{owner_role} LOGIN NOSUPERUSER NOBYPASSRLS CREATEROLE PASSWORD #{quote_literal(owner_password)}",
      []
    )

    query!(Repo, "CREATE ROLE #{app_role} LOGIN PASSWORD #{quote_literal(app_password)}", [])

    owner_url =
      url
      |> URI.parse()
      |> Map.put(:userinfo, "#{owner_role}:#{URI.encode_www_form(owner_password)}")
      |> URI.to_string()

    app_url =
      url
      |> URI.parse()
      |> Map.put(:userinfo, "#{app_role}:#{URI.encode_www_form(app_password)}")
      |> URI.to_string()

    {:ok, owner_repo} =
      Repo.start_link(name: nil, url: owner_url, pool: DBConnection.ConnectionPool, pool_size: 2)

    {:ok, app_repo} =
      Repo.start_link(name: nil, url: app_url, pool: DBConnection.ConnectionPool, pool_size: 2)

    assert %{superuser?: false, bypassrls?: false, createrole?: true} =
             role_privileges(owner_repo)

    Process.unlink(owner_repo)
    Process.unlink(app_repo)

    on_exit(fn ->
      stop_repo(owner_repo)
      stop_repo(app_repo)
      # Self-sufficient teardown: schemas this substrate created die first
      # (a role owning objects cannot drop), then the roles. The database
      # CREATE grant must go before the owner role itself can drop.
      Repo.put_dynamic_repo(Repo)
      _ = SQL.query(Repo, ~s{REVOKE CREATE ON DATABASE #{database_name()} FROM #{owner_role}}, [])
      drop_role_quietly(Repo, owner_role)
      drop_role_quietly(Repo, app_role)
    end)

    # Credentials stay out of returned maps (ExUnit prints them on failure);
    # the URLs live in the process dictionary.
    Process.put({__MODULE__, :owner_url}, owner_url)
    Process.put({__MODULE__, :app_url}, app_url)

    {:ok,
     %{
       bootstrap_repo: Repo,
       owner_repo: owner_repo,
       app_repo: app_repo,
       owner_role: owner_role,
       app_role: app_role
     }}
  end

  defp random_password do
    :crypto.strong_rand_bytes(18) |> Base.url_encode64(padding: false)
  end

  defp quote_literal(value), do: "'" <> String.replace(value, "'", "''") <> "'"

  defp drop_role_quietly(repo, role) do
    SQL.query!(repo, "DROP OWNED BY #{role}", [])
    SQL.query!(repo, "DROP ROLE #{role}", [])

    :ok
  end

  # ------------------------------------------------------------------
  # Store + RLS installation
  # ------------------------------------------------------------------

  defp install_rls_store!(tier1) do
    install_rls_store_with_matrix!(tier1)
  end

  defp install_rls_store_with_matrix!(context) do
    unique = Ecto.UUID.generate() |> String.replace("-", "")
    prefix = "ash_onetime_rls_#{unique}"
    temporary = Path.join(System.tmp_dir!(), "ash_onetime_rls_#{unique}")
    migrations = Path.join(temporary, "migrations")
    install_module = Module.concat([Repo, Migrations, InstallAshOnetime])

    on_exit(fn ->
      try do
        drop_installation!(prefix)
      after
        :code.purge(install_module)
        :code.delete(install_module)
        File.rm_rf!(temporary)
      end
    end)

    Mix.Task.reenable("ash_onetime.gen.migrations")

    arguments = [
      "--repo",
      inspect(Repo),
      "--migrations-path",
      migrations,
      "--timestamp",
      "20261109000000"
    ]

    arguments =
      if context[:app_role] do
        {:config, app, key} = Migration.role_config(context.app_role)
        arguments ++ ["--role-config", "#{app}:#{key}"]
      else
        arguments
      end

    GenerateMigrations.run(arguments)

    [install_path] = Path.wildcard(Path.join(migrations, "*_install_ash_onetime.exs"))
    [{^install_module, _}] = Code.compile_file(install_path)
    install_version = 2_026_110_900_000

    install_repo = context[:install_repo] || Repo

    try do
      provision_schema!(context, install_repo, prefix)
      :ok = Ecto.Migrator.up(Repo, install_version, install_module, prefix: prefix, log: false)
      harden_row_security!(context, install_repo, prefix)

      Map.merge(context, %{prefix: prefix, temporary: temporary})
    after
      Repo.put_dynamic_repo(Repo)
    end
  end

  defp provision_schema!(_context, Repo, prefix) do
    query!(Repo, ~s{CREATE SCHEMA "#{prefix}"}, [])
  end

  defp provision_schema!(context, install_repo, prefix) do
    owner_role = context.owner_role

    query!(Repo, ~s{GRANT CREATE ON DATABASE #{database_name()} TO #{owner_role}}, [])
    Repo.put_dynamic_repo(install_repo)
    query!(install_repo, ~s{CREATE SCHEMA "#{prefix}"}, [])
    Repo.put_dynamic_repo(Repo)
    query!(Repo, ~s{GRANT USAGE ON SCHEMA "#{prefix}" TO #{owner_role}}, [])

    # The runtime role needs schema USAGE for every object it touches — the
    # two-login model includes it alongside the default privileges.
    if context[:app_role] do
      query!(Repo, ~s{GRANT USAGE ON SCHEMA "#{prefix}" TO #{context.app_role}}, [])
    end

    Repo.put_dynamic_repo(install_repo)
  end

  # FORCE row-level security with a per-tenant policy, past-month partitions,
  # and the application role's ordinary DML over the store.
  defp harden_row_security!(context, install_repo, prefix) do
    Repo.put_dynamic_repo(Repo)

    if context[:app_role] do
      for table <- [
            "ash_onetime_idempotency_claims",
            "ash_onetime_nonce_claims",
            "ash_onetime_response_payloads"
          ] do
        query!(
          Repo,
          ~s{GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE "#{prefix}"."#{table}" TO #{context.app_role}},
          []
        )
      end
    end

    Repo.put_dynamic_repo(install_repo)
    apply_rls!(install_repo, prefix, context[:app_role])
    create_partition!(install_repo, prefix, ~D[2026-09-01], ~D[2026-10-01])
    create_partition!(install_repo, prefix, ~D[2026-08-01], ~D[2026-09-01])
  end

  defp install_context(substrate) do
    %{
      install_repo: substrate.owner_repo,
      owner_role: substrate.owner_role,
      app_role: substrate.app_role
    }
  end

  defp apply_rls!(repo, prefix, app_role) do
    for table <- ["ash_onetime_idempotency_claims", "ash_onetime_response_payloads"] do
      query!(repo, ~s{ALTER TABLE "#{prefix}"."#{table}" ENABLE ROW LEVEL SECURITY}, [])
      query!(repo, ~s{ALTER TABLE "#{prefix}"."#{table}" FORCE ROW LEVEL SECURITY}, [])

      query!(
        repo,
        """
        CREATE POLICY tenant_isolation ON "#{prefix}"."#{table}" TO #{app_role || "CURRENT_USER"}
        USING (logical_partition = current_setting('#{@tenant_setting}', true))
        """,
        []
      )
    end

    :ok
  end

  defp create_partition!(repo, prefix, from, until) do
    name = partition_name(from)

    query!(
      repo,
      """
      CREATE TABLE "#{prefix}"."#{name}" PARTITION OF "#{prefix}"."ash_onetime_response_payloads"
      FOR VALUES FROM ('#{Date.to_iso8601(from)}') TO ('#{Date.to_iso8601(until)}')
      """,
      []
    )

    copy_parent_rls!(repo, prefix, name)
    name
  end

  # The install-side twin of Postgres.copy_parent_row_security/3: children
  # are directly queryable by name, so they carry the parent's flags and
  # policies. This is the two-login isolation the b-1 change pins.
  defp copy_parent_rls!(repo, prefix, child) do
    relation = ~s("#{prefix}"."#{child}")

    query!(
      repo,
      ~s|SELECT "#{Postgres.routine_schema(prefix)}".ash_onetime_maintenance_copy_policy($1::text::regclass::oid)|,
      [relation]
    )

    query!(
      repo,
      ~s|SELECT "#{Postgres.routine_schema(prefix)}".ash_onetime_maintenance_reset_acl($1::text::regclass::oid,true)|,
      [relation]
    )
  end

  defp shift_months(date, offset) do
    index = date.year * 12 + date.month - 1 + offset
    Date.new!(div(index, 12), rem(index, 12) + 1, 1)
  end

  defp partition_name(month_start) do
    "ash_onetime_response_payloads_#{month_start.year}_#{String.pad_leading(Integer.to_string(month_start.month), 2, "0")}"
  end

  defp insert_payload!(prefix, partition, logical_partition, date) do
    tenant_repo = start_tenant_repo(database_url(), logical_partition)

    query!(
      tenant_repo,
      """
      INSERT INTO "#{prefix}"."#{partition}"
        (logical_partition, partition_date, claim_id, encoded_response)
      VALUES ($1, $2, $3::uuid, $4)
      """,
      [logical_partition, date, Ecto.UUID.dump!(Ecto.UUID.generate()), <<0, 1, 2, 3>>]
    )

    stop_repo(tenant_repo)
    :ok
  end

  # A completed claim past its retention horizon, with the one payload row
  # the delete-guard trigger demands on deletion. The insert path here is
  # direct SQL with Elixir-side hashes (the store would mint real ones we do
  # not need for cleanup).
  defp insert_completed_claim!(prefix, logical_partition, response_partition_date) do
    tenant_repo = start_tenant_repo(database_url(), logical_partition)
    claim_id = Ecto.UUID.dump!(Ecto.UUID.generate())
    hash = :crypto.hash(:sha256, claim_id)

    StoreCase.restore_fixture!(
      tenant_repo,
      """
      INSERT INTO "#{prefix}"."ash_onetime_idempotency_claims"
        (id, logical_partition, operation_hash, scope_hash, key_hash, fingerprint, state,
         response_partition, response_codec, response_digest, admitted_at, retain_until, inserted_at)
      VALUES ($1::uuid, $2, $3, $3, $3, $3, 'complete',
              $4::date, 'json', $3,
              transaction_timestamp() - interval '2 hours',
              transaction_timestamp() - interval '1 hour',
              transaction_timestamp() - interval '2 hours')
      """,
      [claim_id, logical_partition, hash, response_partition_date]
    )

    query!(
      tenant_repo,
      """
      INSERT INTO "#{prefix}"."ash_onetime_response_payloads"
        (logical_partition, partition_date, claim_id, encoded_response)
      VALUES ($1, $2::date, $3::uuid, $4)
      """,
      [logical_partition, response_partition_date, claim_id, <<0, 1, 2, 3>>]
    )

    stop_repo(tenant_repo)
    :ok
  end

  defp partition_exists?(prefix, partition) do
    result =
      SQL.query!(
        Repo,
        """
        SELECT EXISTS (
          SELECT 1
          FROM pg_inherits
          JOIN pg_class parent ON parent.oid = pg_inherits.inhparent
          JOIN pg_namespace ns ON ns.oid = parent.relnamespace
          JOIN pg_class child ON child.oid = pg_inherits.inhrelid
          WHERE ns.nspname = $1 AND parent.relname = 'ash_onetime_response_payloads'
            AND child.relname = $2
        )
        """,
        [prefix, partition]
      )

    result.rows == [[true]]
  end

  defp force_flagged?(prefix, partition) do
    result =
      SQL.query!(
        Repo,
        """
        SELECT c.relforcerowsecurity
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = $2
        """,
        [prefix, partition]
      )

    result.rows == [[true]]
  end

  defp scalar!(repo, sql, params) do
    result = SQL.query!(query_repo(repo), sql, params)
    [[value]] = result.rows
    value
  end

  defp drop_installation!(prefix) do
    Repo.put_dynamic_repo(Repo)
    SQL.query!(Repo, ~s{DROP SCHEMA IF EXISTS "#{prefix}" CASCADE}, [])
    :ok
  end

  @tag @rls_prune_tier
  test "prune and covered roll record success after a short runs-table lock" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))

    # Keep the overlap on the runs ledger by leaving only the installed forward months.
    for month <- [~D[2026-08-01], ~D[2026-09-01]] do
      query!(
        substrate.owner_repo,
        "DROP TABLE #{payload_relation(prefix, partition_name(month))}"
      )
    end

    test = self()
    schema = ~s("#{Postgres.routine_schema(prefix)}")
    runs = ~s("#{prefix}".ash_onetime_maintenance_runs)
    status_repo = start_tenant_repo(owner_url(), "tenant-a")

    status =
      start_maintenance!(status_repo, fn ->
        Repo.transaction(fn ->
          assert %{"checks" => %{"trust" => true}} =
                   scalar!(Repo, "SELECT #{schema}.ash_onetime_maintenance_status()", [])

          # Exercise the conflicting runs lock even when status uses a read lock.
          query!(Repo, "LOCK TABLE ONLY #{runs} IN SHARE UPDATE EXCLUSIVE MODE")
          send(test, :runs_locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    on_exit(fn -> send(status.pid, :release) end)
    assert_receive :runs_locked, 5_000

    prune =
      start_maintenance!(substrate.owner_repo, fn ->
        SQL.query(
          substrate.owner_repo,
          "SELECT #{schema}.ash_onetime_prune_payload_partitions(1,5000)",
          []
        )
      end)

    roll =
      start_maintenance!(substrate.owner_repo, fn ->
        Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 1)
      end)

    assert runs_waiters(runs, [prune, roll], 600) == 2
    send(status.pid, :release)
    assert {:ok, :ok} = Task.await(status, 2_000)

    assert {:ok, %{rows: [[%{"dropped" => 0, "kept" => 0, "refusals" => %{}}]]}} =
             Task.await(prune, :infinity)

    assert {:ok, %{partitions_created: 0}} = Task.await(roll, :infinity)

    assert %{rows: [["prune", "0"], ["roll", "0"]]} =
             query!(
               Repo,
               """
               SELECT step, coalesce(last_counts->>'kept', last_counts->>'partitions_created')
               FROM #{runs} WHERE step IN ('prune', 'roll') AND last_success_at IS NOT NULL
               ORDER BY step
               """
             )
  end

  defp runs_waiters(_runs, _tasks, 0), do: 0

  defp runs_waiters(runs, tasks, attempts) do
    count =
      scalar!(
        Repo,
        """
        SELECT count(*) FROM pg_locks WHERE relation=$1::text::regclass
          AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
          AND mode='ShareUpdateExclusiveLock' AND NOT granted
        """,
        [runs]
      )

    if count == length(tasks) or not Enum.all?(tasks, &Process.alive?(&1.pid)) do
      count
    else
      Process.sleep(5)
      runs_waiters(runs, tasks, attempts - 1)
    end
  end

  @tag @rls_prune_tier
  test "prune reaches an empty month after occupied months with two trust scans" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))
    put_prune_budget(2_000)

    for offset <- 0..3 do
      month = shift_months(~D[2026-08-01], -offset)
      partition = partition_name(month)

      if offset > 0 do
        create_partition!(substrate.owner_repo, prefix, month, shift_months(month, 1))
      end

      insert_payload!(prefix, partition, "tenant-b", Date.add(month, 14))
    end

    trust = ~s|"#{Postgres.routine_schema(prefix)}".ash_onetime_maintenance_trust()|

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               query!(Repo, "SET LOCAL track_functions = 'pl'")
               result = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 5)

               assert scalar!(
                        Repo,
                        "SELECT calls FROM pg_stat_xact_user_functions WHERE funcid=$1::text::regprocedure",
                        [trust]
                      ) == 2

               assert {:ok,
                       %{
                         payload_partitions: 1,
                         payload_partitions_kept: 4,
                         payload_partitions_refused: %{}
                       }} = result

               :checked
             end)
  end

  @tag @rls_prune_tier
  test "prune refuses a child owned by another role before observing the parent holder" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))
    child = payload_relation(prefix, partition_name(~D[2026-08-01]))
    query!(Repo, "ALTER TABLE #{child} OWNER TO #{substrate.app_role}")

    holder = hold_reader!(substrate.owner_repo, prefix)
    schema = ~s("#{Postgres.routine_schema(prefix)}")

    task =
      start_maintenance!(substrate.owner_repo, fn ->
        SQL.query(
          substrate.owner_repo,
          "SELECT #{schema}.ash_onetime_prune_payload_partitions(1,5000)",
          []
        )
      end)

    assert {:ok, {:ok, %{rows: [[report]]}}} = Task.yield(task, 1_500)

    assert %{"dropped" => 0, "kept" => 1, "refusals" => %{"not_owner" => 1}, "blocked" => true} =
             report

    release_reader!(holder)
  end

  @tag @rls_prune_tier
  @tag rls_prune_empty_probe_rollback_mutation: true
  test "an empty probe releases its child lock before a persistent parent refusal" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))
    holder = hold_reader!(substrate.owner_repo, prefix)
    put_repo(substrate.owner_repo)

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               result = prune_counts!(Postgres.for_repo(Repo, prefix), 100, 1)
               assert exclusive_child_locks(prefix) == 0
               assert {:ok, %{payload_partitions_refused: %{lock_unavailable: 1}}} = result
               :checked
             end)

    release_reader!(holder)
  end

  # A lock budget starts with its lock work. Holding the plan longer than the gate's
  # observe window, then leaving a holder the gate sees and releasing it during that
  # window, clears the gate. A budget charged with the plan would have less than one
  # window left at the gate and refuse with no holder left.
  @roll_observe_ms 2_500
  @prune_budget_ms 5_000

  @tag @rls_prune_tier
  @tag roll_lock_budget_start_mutation: true
  test "a slow roll plan leaves the whole lock budget for the gate" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))
    current = payload_relation(prefix, current_month_child())
    # The holders get their own pool; the owner pool keeps a connection for the operation.
    holders = start_tenant_repo(owner_url(), "tenant-a")
    plan_holder = hold_exclusive!(holders, current)

    task =
      start_maintenance!(substrate.owner_repo, fn ->
        Postgres.roll_partitions(Postgres.for_repo(Repo, prefix), 24)
      end)

    assert await_relation_waiter(task, current) == :waiting
    gate_holder = hold_reader!(holders, prefix)
    Process.sleep(@roll_observe_ms)
    release_reader!(plan_holder)

    assert observe_phase(prefix, task, "roll") == :sleeping
    release_reader!(gate_holder)

    assert {:ok, %{partitions_created: count}} = Task.await(task, :infinity)
    assert count > 0
  end

  @tag @rls_prune_tier
  @tag prune_lock_budget_start_mutation: true
  test "a slow prune plan leaves the whole pass budget for the gate" do
    substrate = rls_substrate!()
    %{prefix: prefix} = install_rls_store!(install_context(substrate))
    put_prune_budget(@prune_budget_ms)
    current = payload_relation(prefix, current_month_child())
    # The holders get their own pool; the owner pool keeps a connection for the operation.
    holders = start_tenant_repo(owner_url(), "tenant-a")
    plan_holder = hold_exclusive!(holders, current)

    task =
      start_maintenance!(substrate.owner_repo, fn ->
        prune_counts!(Postgres.for_repo(Repo, prefix), 100, 1)
      end)

    assert await_relation_waiter(task, current) == :waiting
    gate_holder = hold_reader!(holders, prefix)
    Process.sleep(div(@prune_budget_ms, 2))
    release_reader!(plan_holder)

    assert observe_phase(prefix, task, "prune") == :sleeping
    release_reader!(gate_holder)

    assert {:ok, %{payload_partitions: 1, payload_partitions_refused: %{}}} =
             Task.await(task, :infinity)
  end

  defp current_month_child do
    month = scalar!(Repo, "SELECT date_trunc('month', now() AT TIME ZONE 'UTC')::date", [])
    partition_name(month)
  end

  defp hold_exclusive!(repo, relation) do
    test = self()

    task =
      start_maintenance!(repo, fn ->
        Repo.transaction(
          fn ->
            query!(repo, "LOCK TABLE ONLY #{relation} IN ACCESS EXCLUSIVE MODE")
            send(test, {:reader_held, self()})

            receive do
              :release -> :ok
            end
          end,
          timeout: :infinity
        )
      end)

    on_exit(fn -> send(task.pid, :release) end)
    pid = task.pid
    assert_receive {:reader_held, ^pid}, 2_000
    task
  end

  defp await_relation_waiter(task, relation) do
    waiting? =
      scalar!(
        Repo,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE relation = $1::text::regclass AND NOT granted)",
        [relation]
      )

    cond do
      waiting? ->
        :waiting

      not Process.alive?(task.pid) ->
        :finished

      true ->
        Process.sleep(5)
        await_relation_waiter(task, relation)
    end
  end
end
