# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.NonceCleanupBoundUpgradeTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    alias AshOnetime.{Error, Transaction, Verified}
    alias AshOnetime.Test.{Clock, Migration, ShippedMigrations}
    alias Mix.Tasks.AshOnetime.Gen.Migrations, as: Generator
    @moduletag hash_partitions: partitioning
    @moduletag install_in_test: true

    @tag :enforcement_nonce_bound_upgrade_mutation
    test "#{partitioning || "plain"}: the 1.x upgrade creates a readable nonce cleanup bound",
         c do
      install_historical(c, unquote(partitioning))
      bound = rel(c, "ash_onetime_nonce_cleanup_bound")
      external = Generator.render_external_state_upgrade(Repo, [])

      maintenance =
        Generator.render_maintenance_upgrade(Repo,
          maintenance_role: Migration.role_config(c.maintainer)
        )

      before = scalar(c.owner_repo, "SELECT clock_timestamp()")
      assert :ok = migrate(c, 13, external)

      installed = scalar(c.owner_repo, "SELECT cutoff FROM #{bound}")
      assert DateTime.compare(installed, before) != :lt

      privilege = "SELECT has_table_privilege($1::name, $2::text, $3::text)"
      assert scalar(c.owner_repo, privilege, [c.runtime, bound, "SELECT"])
      refute scalar(c.owner_repo, privilege, [c.runtime, bound, "INSERT,UPDATE,DELETE"])

      # Without maintenance, the external-state cleanup routine also moves the bound.
      assert scalar(c.owner_repo, "SELECT #{rel(c, "ash_onetime_cleanup_nonce")}(100)") == 0
      advanced = scalar(c.owner_repo, "SELECT cutoff FROM #{bound}")
      assert DateTime.compare(advanced, installed) == :gt

      assert :ok = migrate(c, 14, maintenance)

      assert {:ok, %{rows: [[%{"checks" => %{"trust" => true}} = facts]]}} =
               step(c, "ash_onetime_maintenance_status", "")

      assert is_binary(facts["nonce_cleanup_bound"])

      [[id]] =
        SQL.query!(
          c.runtime_repo,
          "SELECT id FROM #{rel(c, "ash_onetime_idempotency_claims")}",
          []
        ).rows

      complete_claim(c, Ecto.UUID.load!(id))
      assert :ok = migrate(c, 14, maintenance, :down)
      assert scalar(c.runtime_repo, "SELECT count(*) FROM #{bound}") == 1
      assert :ok = migrate(c, 13, external, :down)
      assert scalar(c.owner_repo, "SELECT to_regclass($1::text) IS NULL", [bound])

      # The 1.x nonce guard fires on DELETE only, in every replication mode.
      assert [["A", definition]] =
               SQL.query!(
                 c.owner_repo,
                 "SELECT tgenabled::text,pg_get_triggerdef(oid) FROM pg_trigger WHERE tgrelid=$1::text::regclass AND tgname='ash_onetime_nonce_delete_guard'",
                 [rel(c, "ash_onetime_nonce_claims")]
               ).rows

      assert definition =~ "BEFORE DELETE ON"
    end

    @tag :nonce_bound_consumer_handover
    test "#{partitioning || "plain"}: a consumer's sweep cutoff moves the bound, prune runs and a swept proof is refused",
         c do
      install_historical(c, unquote(partitioning))
      claims = rel(c, "ash_onetime_nonce_claims")
      sweeps = rel(c, "consumer_sweeps")
      record = rel(c, "consumer_record_sweep")
      external = Generator.render_external_state_upgrade(Repo, [])

      maintenance =
        Generator.render_maintenance_upgrade(Repo,
          maintenance_role: Migration.role_config(c.maintainer)
        )

      SQL.query!(c.owner_repo, "CREATE TABLE #{sweeps} (cutoff timestamptz NOT NULL)", [])

      SQL.query!(
        c.owner_repo,
        "CREATE FUNCTION #{record}() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO #{sweeps} VALUES (OLD.retain_until); RETURN OLD; END$$",
        []
      )

      SQL.query!(
        c.owner_repo,
        "CREATE TRIGGER consumer_sweep AFTER DELETE ON #{claims} FOR EACH ROW EXECUTE FUNCTION #{record}()",
        []
      )

      # A recorded cutoff past the database clock, as a clock that ran ahead leaves it.
      SQL.query!(
        c.owner_repo,
        "INSERT INTO #{sweeps} VALUES (clock_timestamp() + interval '1 hour')",
        []
      )

      # The external-state migration refuses the extra trigger, so it goes first.
      assert {:error,
              %Postgrex.Error{
                postgres: %{message: "untrusted_dependency: upgrade relation shape" <> _}
              }} = migrate(c, 13, external)

      # (a) The record stays in the consumer's table; its trigger and function go.
      SQL.query!(c.owner_repo, "DROP TRIGGER consumer_sweep ON #{claims}", [])
      SQL.query!(c.owner_repo, "DROP FUNCTION #{record}()", [])

      # (b) The package migrations run.
      assert :ok = migrate(c, 13, external)
      assert :ok = migrate(c, 14, maintenance)

      # (c) The saved cutoff moves the bound, then the record goes.
      saved = scalar(c.owner_repo, "SELECT max(cutoff) FROM #{sweeps}")

      assert {:ok, %{rows: [[^saved]]}} =
               SQL.query(
                 c.maintainer_repo,
                 "SELECT #{routine(c, "ash_onetime_raise_nonce_cleanup_bound")}($1::timestamptz)",
                 [saved]
               )

      SQL.query!(c.owner_repo, "DROP TABLE #{sweeps}", [])

      relation = rel(c, "ash_onetime_nonce_cleanup_bound")
      assert scalar(c.owner_repo, "SELECT cutoff FROM #{relation}") == saved

      assert {:ok, %{rows: [[%{"checks" => %{"trust" => true}}]]}} =
               step(c, "ash_onetime_maintenance_status", "")

      # (d) The package's prune runs on the handed-over store and removes an expired claim.
      SQL.query!(
        c.runtime_repo,
        "INSERT INTO #{claims} (id,logical_partition,operation_hash,scope_hash,key_hash,issued_at,admitted_at,retain_until,inserted_at,verifier_id) VALUES (gen_random_uuid(),'global',sha256('operation'::bytea),sha256('scope'::bytea),sha256('expired'::bytea),transaction_timestamp()-interval '2 days',transaction_timestamp()-interval '2 days',transaction_timestamp()-interval '1 day',transaction_timestamp()-interval '2 days','test')",
        []
      )

      assert {:ok, %{rows: [[1]]}} = step(c, "ash_onetime_cleanup_nonce", "100")
      assert scalar(c.owner_repo, "SELECT count(*) FROM #{claims}") == 0

      assert DateTime.compare(scalar(c.owner_repo, "SELECT cutoff FROM #{relation}"), saved) !=
               :lt

      # (e) A proof the consumer spent and swept before the upgrade has no row left; its
      # acceptance deadline is at or before the handed-over cutoff, so it stays refused.
      issued = scalar(c.owner_repo, "SELECT transaction_timestamp()")
      Clock.freeze(issued)
      {:ok, verified} = Verified.new(key: "swept", issued_at: issued, verifier_id: "handover")

      options = [
        operation: {__MODULE__, :nonce},
        partition: "global",
        prefix: c.schema,
        scope: "principal",
        key: "swept",
        verified: [verified],
        max_age: 300,
        retain_for: 664,
        clock_skew: 0,
        clock: Clock
      ]

      assert {:ok, {:error, %Error{code: :invalid_nonce_window}}} =
               runtime_transaction(c, fn -> Transaction.nonce(Repo, options) end)

      assert scalar(c.owner_repo, "SELECT count(*) FROM #{claims}") == 0
    end

    defp install_historical(c, partitions) do
      options = if partitions, do: [hash_partitions: partitions], else: []
      assert :ok = migrate(c, 10, ShippedMigrations.render("v0.6.0", :render, Repo, options))

      assert :ok =
               migrate(
                 c,
                 11,
                 ShippedMigrations.render("v1.1.0", :render_logical_partition_upgrade, Repo, [])
               )

      assert :ok = migrate(c, 12, Generator.render_operation_hold_upgrade(Repo, []))

      SQL.query!(
        c.runtime_repo,
        """
        INSERT INTO #{rel(c, "ash_onetime_idempotency_claims")}
          (id,operation_hash,scope_hash,key_hash,fingerprint,admitted_at,retain_until,inserted_at)
        VALUES (gen_random_uuid(),sha256('operation'::bytea),sha256('scope'::bytea),sha256('key'::bytea),sha256('request'::bytea),transaction_timestamp(),transaction_timestamp()+interval '1 day',transaction_timestamp())
        """,
        []
      )
    end

    defp migrate(c, version, source, direction \\ :up) do
      module = Module.concat(__MODULE__, "Migration#{System.unique_integer([:positive])}")

      source =
        Regex.replace(~r/defmodule [A-Za-z0-9_.]+ do/, source, "defmodule #{inspect(module)} do",
          global: false
        )

      Code.compile_string(source)
      previous = Repo.put_dynamic_repo(c.owner_repo)

      try do
        apply(Ecto.Migrator, direction, [Repo, version, module, [prefix: c.schema, log: false]])
      rescue
        error in Postgrex.Error -> {:error, error}
      after
        Repo.put_dynamic_repo(previous)
        :code.purge(module)
        :code.delete(module)
      end
    end
  end
end
