# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.InstallMismatchTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    @moduletag hash_partitions: partitioning
    @moduletag install_in_test: true

    @tag :enforcement_maintenance_upgrade_validation_mutation
    test "#{partitioning || "plain"}: maintenance upgrade authenticates the current relation shape",
         c do
      options = if c[:hash_partitions], do: [hash_partitions: c.hash_partitions], else: []
      alias AshOnetime.Test.Migration
      alias AshOnetime.Test.{SchemaFixture, ShippedMigrations}
      alias Mix.Tasks.AshOnetime.Gen.Migrations, as: Generator

      assert :ok =
               SchemaFixture.migrate!(
                 c,
                 ShippedMigrations.render("v0.6.0", :render, Repo, options),
                 10
               )

      assert :ok =
               SchemaFixture.migrate!(c, Generator.render_logical_partition_upgrade(Repo, []), 11)

      assert :ok =
               SchemaFixture.migrate!(c, Generator.render_operation_hold_upgrade(Repo, []), 12)

      assert :ok =
               SchemaFixture.migrate!(c, Generator.render_external_state_upgrade(Repo, []), 13)

      # Tamper one leaf only, so the owning refusal cannot depend on which
      # inherited copy of a root constraint the catalog visits first.
      payload =
        scalar(
          c.owner_repo,
          "SELECT c.relname FROM pg_partition_tree($1::text::regclass) t JOIN pg_class c ON c.oid=t.relid WHERE t.isleaf ORDER BY c.relname LIMIT 1",
          [rel(c, "ash_onetime_response_payloads")]
        )

      SQL.query!(
        c.owner_repo,
        "ALTER TABLE ONLY #{rel(c, payload)} ADD CONSTRAINT consumer_check CHECK (octet_length(encoded_response)>0)",
        []
      )

      error =
        assert_raise Postgrex.Error, fn ->
          SchemaFixture.migrate!(
            c,
            Generator.render_maintenance_upgrade(Repo,
              maintenance_role: Migration.role_config(c.maintainer)
            ),
            20_261_116_000_002
          )
        end

      assert error.postgres.pg_code == "P0001"

      assert error.postgres.message ==
               "untrusted_dependency: upgrade relation shape #{payload}"
    end

    test "#{partitioning || "plain"}: missing external state refuses before a claim write", c do
      assert :ok = install(c)

      SQL.query!(
        c.owner_repo,
        "ALTER TABLE #{rel(c, "ash_onetime_idempotency_claims")} DROP COLUMN effect_attempt CASCADE",
        []
      )

      assert %Result{status: :failure, reason: :install_mismatch} =
               Postgres.claim_committed(target(c), request!("missing-state"),
                 lock_timeout_ms: 300
               )

      assert scalar(
               c.owner_repo,
               "SELECT count(*) FROM #{rel(c, "ash_onetime_idempotency_claims")}"
             ) == 0
    end
  end
end
