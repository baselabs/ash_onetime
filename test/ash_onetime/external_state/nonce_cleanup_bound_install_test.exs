# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.NonceCleanupBoundInstallTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    @moduletag hash_partitions: partitioning
    @moduletag install_in_test: true

    @tag :enforcement_trust_nonce_bound_readable_mutation
    test "#{partitioning || "plain"}: install trusts a nonce cleanup bound every role can read",
         c do
      result = install(c)
      assert result == :ok

      assert {:ok, %{rows: [[%{"checks" => %{"acl" => true, "trust" => true}}]]}} =
               step(c, "ash_onetime_maintenance_status", "")
    end

    @tag :enforcement_acl_nonce_bound_readable_mutation
    test "#{partitioning || "plain"}: the package ACL refuses a write grant on the nonce cleanup bound",
         c do
      assert :ok = install(c)

      SQL.query!(
        c.owner_repo,
        "GRANT UPDATE ON #{rel(c, "ash_onetime_nonce_cleanup_bound")} TO #{q(c.runtime)}",
        []
      )

      assert {:ok, %{rows: [[%{"checks" => %{"acl" => false, "trust" => false}}]]}} =
               step(c, "ash_onetime_maintenance_status", "")
    end
  end
end
