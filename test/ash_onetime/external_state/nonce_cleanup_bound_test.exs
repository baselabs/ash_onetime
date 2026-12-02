# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.NonceCleanupBoundTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    alias Mix.Tasks.AshOnetime.Doctor
    import ExUnit.CaptureIO
    @moduletag hash_partitions: partitioning

    @tag :enforcement_reference_always_nonce_bound_mutation
    test "#{partitioning || "plain"}: the reference shape authenticates the nonce cleanup bound",
         c do
      reference =
        scalar(c.owner_repo, "SELECT #{routine(c, "ash_onetime_maintenance_reference")}(false)")

      actual =
        scalar(
          c.owner_repo,
          "SELECT #{routine(c, "ash_onetime_maintenance_shape")}($1::text::regclass)",
          [bound(c)]
        )

      assert "ash_onetime_nonce_cleanup_bound" in reference["package_roots"]
      assert reference["ash_onetime_nonce_cleanup_bound"] == actual
    end

    test "#{partitioning || "plain"}: trust refuses a consumer trigger on the nonce cleanup bound",
         c do
      SQL.query!(
        c.owner_repo,
        "CREATE TRIGGER consumer_bound AFTER UPDATE ON #{bound(c)} FOR EACH ROW EXECUTE FUNCTION #{routine(c, "ash_onetime_guard_nonce_bound")}()",
        []
      )

      try do
        assert {:error,
                %Postgrex.Error{
                  postgres: %{
                    message: "untrusted_dependency: relation shape ash_onetime_nonce_cleanup_bound"
                  }
                }} = step(c, "ash_onetime_cleanup_nonce", "100")
      after
        SQL.query!(c.owner_repo, "DROP TRIGGER consumer_bound ON #{bound(c)}", [])
      end
    end

    @tag :enforcement_nonce_bound_shape_mutation
    test "#{partitioning || "plain"}: the nonce cleanup bound holds exactly one row", c do
      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "23514"}}}} =
               insert_bound(c, false)

      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "23505"}}}} =
               insert_bound(c, true)

      assert scalar(c.owner_repo, "SELECT count(*) FROM #{bound(c)}") == 1
    end

    @tag :enforcement_nonce_bound_delete_refusal_mutation
    test "#{partitioning || "plain"}: the nonce cleanup bound cannot be deleted", c do
      assert {:error, %Postgrex.Error{postgres: %{pg_code: "23514"}}} =
               SQL.query(c.owner_repo, "DELETE FROM #{bound(c)}", [])

      assert scalar(c.owner_repo, "SELECT count(*) FROM #{bound(c)}") == 1
    end

    @tag :enforcement_nonce_bound_monotonic_mutation
    test "#{partitioning || "plain"}: the nonce cleanup bound never moves backwards", c do
      before = cutoff(c)

      assert {:error, %Postgrex.Error{postgres: %{pg_code: "23514"}}} =
               SQL.query(
                 c.owner_repo,
                 "UPDATE #{bound(c)} SET cutoff = cutoff - interval '1 second'",
                 []
               )

      assert cutoff(c) == before
    end

    @tag :enforcement_nonce_bound_always_guard_mutation
    test "#{partitioning || "plain"}: replica mode cannot lower the nonce cleanup bound", c do
      owner = connection!(c, :owner, 1)
      before = cutoff(c)
      SQL.query!(owner, "SET session_replication_role = replica", [])

      try do
        assert {:error, %Postgrex.Error{postgres: %{pg_code: "23514"}}} =
                 SQL.query(
                   owner,
                   "UPDATE #{bound(c)} SET cutoff = cutoff - interval '1 second'",
                   []
                 )
      after
        SQL.query!(owner, "SET session_replication_role = origin", [])
      end

      assert cutoff(c) == before
    end

    @tag :enforcement_nonce_bound_update_lock_mutation
    test "#{partitioning || "plain"}: an admission holding the bound key delays a bound update",
         c do
      admission = connection!(c, :runtime, 1)
      owner = connection!(c, :owner, 1)
      previous = Repo.put_dynamic_repo(admission)

      try do
        assert {:ok, {:error, %Postgrex.Error{postgres: %{pg_code: "55P03"}}}} =
                 Repo.transaction(fn ->
                   SQL.query!(
                     admission,
                     "SELECT pg_advisory_xact_lock_shared(1095716418, bound.tableoid::integer) FROM #{bound(c)} AS bound",
                     []
                   )

                   SQL.query!(owner, "SET lock_timeout = '200ms'", [])
                   result = SQL.query(owner, "UPDATE #{bound(c)} SET cutoff = cutoff", [])
                   SQL.query!(owner, "RESET lock_timeout", [])
                   result
                 end)
      after
        Repo.put_dynamic_repo(previous)
      end
    end

    @tag :enforcement_nonce_bound_handover_arguments_mutation
    test "#{partitioning || "plain"}: the bound handover refuses missing and infinite cutoffs",
         c do
      before = cutoff(c)

      for argument <- ["NULL", "'infinity'::timestamptz"] do
        assert {:error, %Postgrex.Error{postgres: %{pg_code: "22023"}}} =
                 step(c, "ash_onetime_raise_nonce_cleanup_bound", argument)
      end

      assert cutoff(c) == before
    end

    @tag :enforcement_nonce_bound_handover_only_mutation
    test "#{partitioning || "plain"}: the bound handover never lowers the bound", c do
      before = cutoff(c)

      assert {:ok, %{rows: [[^before]]}} =
               step(
                 c,
                 "ash_onetime_raise_nonce_cleanup_bound",
                 "'2000-01-01 00:00:00+00'::timestamptz"
               )

      assert cutoff(c) == before

      assert {:ok, %{rows: [[raised]]}} =
               step(c, "ash_onetime_raise_nonce_cleanup_bound", "clock_timestamp()")

      assert DateTime.compare(raised, before) == :gt
      assert cutoff(c) == raised
    end

    @tag :enforcement_nonce_cleanup_bound_advance_mutation
    test "#{partitioning || "plain"}: nonce cleanup moves the bound on an empty batch", c do
      before = cutoff(c)
      assert {:ok, %{rows: [[0]]}} = step(c, "ash_onetime_cleanup_nonce", "100")
      assert DateTime.compare(cutoff(c), before) == :gt
    end

    @tag :enforcement_nonce_guard_swept_bound_mutation
    test "#{partitioning || "plain"}: a nonce claim above the bound cannot be deleted directly",
         c do
      above = insert_nonce(c, "above", 1)
      covered = insert_nonce(c, "covered", -1)

      assert {:error,
              %Postgrex.Error{
                postgres: %{
                  pg_code: "23514",
                  message: "nonce claim is above the nonce cleanup bound"
                }
              }} = delete_nonce(c, above)

      assert {:ok, %{num_rows: 1}} = delete_nonce(c, covered)
    end

    @tag :enforcement_install_nonce_bound_public_read_mutation
    test "#{partitioning || "plain"}: runtime roles read the nonce cleanup bound and cannot write it",
         c do
      assert {:ok, %{rows: [[%DateTime{}]]}} =
               SQL.query(c.runtime_repo, "SELECT cutoff FROM #{bound(c)}", [])

      assert {:error, %Postgrex.Error{postgres: %{pg_code: "42501"}}} =
               SQL.query(c.runtime_repo, "UPDATE #{bound(c)} SET cutoff = cutoff", [])

      writes = "INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER,REFERENCES"
      privilege = "SELECT has_table_privilege($1::name, $2::text, $3::text)"
      refute scalar(c.owner_repo, privilege, [c.runtime, bound(c), writes])
    end

    test "#{partitioning || "plain"}: maintenance status reports the nonce cleanup bound", c do
      assert {:ok, %{rows: [[facts]]}} = step(c, "ash_onetime_maintenance_status", "")
      assert {:ok, reported, _offset} = DateTime.from_iso8601(facts["nonce_cleanup_bound"])
      assert DateTime.compare(reported, cutoff(c)) == :eq
    end

    @tag :enforcement_doctor_nonce_cleanup_bound_mutation
    test "#{partitioning || "plain"}: doctor refuses a missing nonce cleanup bound", c do
      SQL.query!(c.owner_repo, "ALTER TABLE #{bound(c)} RENAME TO displaced_bound", [])
      previous = Repo.put_dynamic_repo(c.runtime_repo)

      try do
        assert_raise Mix.Error, ~r/check\(s\) failed/, fn ->
          capture_io(fn ->
            Doctor.run(["--repo", inspect(Repo), "--live", "--prefix", c.schema])
          end)
        end
      after
        Repo.put_dynamic_repo(previous)

        SQL.query!(
          c.owner_repo,
          "ALTER TABLE #{rel(c, "displaced_bound")} RENAME TO ash_onetime_nonce_cleanup_bound",
          []
        )
      end
    end

    defp bound(c), do: rel(c, "ash_onetime_nonce_cleanup_bound")

    defp cutoff(c), do: scalar(c.owner_repo, "SELECT cutoff FROM #{bound(c)}")

    defp insert_bound(c, singleton) do
      previous = Repo.put_dynamic_repo(c.owner_repo)

      try do
        Repo.transaction(fn ->
          sql = "INSERT INTO #{bound(c)} (singleton, cutoff) VALUES ($1, transaction_timestamp())"
          Repo.rollback(SQL.query(c.owner_repo, sql, [singleton]))
        end)
      after
        Repo.put_dynamic_repo(previous)
      end
    end

    defp insert_nonce(c, key, offset_microseconds) do
      id = Ecto.UUID.generate()

      SQL.query!(
        c.runtime_repo,
        """
        INSERT INTO #{rel(c, "ash_onetime_nonce_claims")}
          (id,operation_hash,scope_hash,key_hash,issued_at,verifier_id,admitted_at,retain_until,inserted_at)
        SELECT $1::uuid,sha256('bound-operation'::bytea),sha256('scope'::bytea),sha256($2::bytea),
          b.cutoff-interval '1 hour','test',b.cutoff-interval '1 hour',
          b.cutoff+($3::bigint*interval '1 microsecond'),b.cutoff-interval '1 hour'
        FROM #{bound(c)} b
        """,
        [Ecto.UUID.dump!(id), key, offset_microseconds]
      )

      id
    end

    defp delete_nonce(c, id) do
      SQL.query(
        c.runtime_repo,
        "DELETE FROM #{rel(c, "ash_onetime_nonce_claims")} WHERE id=$1::uuid",
        [Ecto.UUID.dump!(id)]
      )
    end
  end
end
