# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.NonceCleanupBoundUpgradeTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    alias AshOnetime.Test.{Migration, ShippedMigrations}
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
