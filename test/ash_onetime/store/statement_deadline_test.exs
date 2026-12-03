# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store.StatementDeadlineTest do
  use ExUnit.Case, async: false

  alias AshOnetime.{Codec, Store}
  alias AshOnetime.Maintenance.Deadline
  alias AshOnetime.Recovery.Binding
  alias AshOnetime.Store.{Postgres, Result}
  alias AshOnetime.Test.{Repo, StoreCase}
  alias Ecto.Adapters.SQL

  @query_event [:ash_onetime, :store_deadline, :query]

  setup do
    %{schema: schema} = StoreCase.install_store!()
    repo = StoreCase.start_unboxed_repo!(telemetry_prefix: Enum.drop(@query_event, -1))
    Repo.put_dynamic_repo(repo)
    %{schema: schema, repo: repo, target: Postgres.for_repo(Repo, schema)}
  end

  @tag :store_statement_timeout_mutation
  test "every Store SQL entry point arms statements on their own connection", c do
    assert_sql_entry_points()
    assert_native_sql_gateways()
    trace = observe_sql()
    target = c.target
    request = StoreCase.idempotency_request("local-store-deadline")
    nonce = StoreCase.idempotency_request("nonce-deadline-locator")
    payload = "store deadline fixture"
    digest = :crypto.hash(:sha256, payload)

    local =
      audit(:claim, trace, fn ->
        {:ok, %Result{status: :admitted, claim: claim}} =
          Repo.transaction(fn -> Store.claim(target, request) end)

        claim
      end)

    audit(:load, trace, fn ->
      assert {:ok, %Result{status: :processing}} =
               Repo.transaction(fn -> Store.load(target, local, []) end)
    end)

    audit(:complete, trace, fn ->
      assert {:ok, %Result{status: :complete}} =
               Repo.transaction(fn -> Store.complete(target, local, "test", digest, payload) end)
    end)

    audit(:release, trace, fn ->
      assert {:ok, {:ok, 0}} = Repo.transaction(fn -> Postgres.release(target, "absent-hold") end)
    end)

    audit(:committed_completion, trace, fn ->
      assert :complete = Store.committed_completion(target, local)
    end)

    audit(:nonce_retention_deadline, trace, fn ->
      assert :not_found =
               Postgres.nonce_retention_deadline(
                 target,
                 nonce.operation_hash,
                 nonce.scope_hash,
                 nonce.key_hash
               )
    end)

    external_request = StoreCase.idempotency_request("external-store-deadline")

    assert {:ok, binding} =
             Binding.capture(nil, %{to_tenant: "store"}, %{}, %{codec: Codec.JSON, digest: digest})

    external_request = %{external_request | recovery_binding: binding}

    external =
      audit(:claim_committed, trace, fn ->
        assert %Result{status: :admitted, claim: claim} =
                 Store.claim_committed(target, external_request)

        claim
      end)

    granted =
      audit(:grant_recovery, trace, fn ->
        assert %Result{status: :processing, claim: claim} =
                 Postgres.grant_recovery(target, external, lock_timeout_ms: 2_000)

        claim
      end)

    audit(:record_outcome_committed, trace, fn ->
      assert %Result{status: :processing, transaction: :committed} =
               Store.record_outcome_committed(target, granted, :held, [])
    end)

    audit(:lock_for_effect, trace, fn ->
      assert {:ok, %Result{claim: %{id: id}}} =
               Repo.transaction(fn -> Store.lock_for_effect(target, granted, []) end)

      assert id == granted.id
    end)

    audit(:recovery_claim, trace, fn ->
      Repo.transaction(fn ->
        Postgres.recovery_claim(target, granted.operation_hash, binding.tenant, granted.id)
      end)
    end)

    audit(:pending_recovery, trace, fn ->
      Repo.transaction(fn ->
        Postgres.pending_recovery(target, granted.operation_hash, binding.tenant, nil, 10)
      end)
    end)

    audit(:complete_external, trace, fn ->
      Repo.transaction(fn ->
        Store.complete_external(target, granted, "test", digest, payload)
      end)
    end)

    audit_maintenance(c, trace)
  end

  test "PostgreSQL cancels a blocked non-maintenance statement within the Repo budget", c do
    repo =
      StoreCase.start_unboxed_repo!(
        timeout: 6_000,
        telemetry_prefix: [:ash_onetime, :store_deadline]
      )

    target = %{c.target | dynamic_repo: repo}
    trace = observe_sql()
    owner = self()

    blocker =
      Task.async(fn ->
        Repo.put_dynamic_repo(c.repo)

        Repo.transaction(fn ->
          SQL.query!(
            c.repo,
            ~s|LOCK TABLE "#{c.schema}".ash_onetime_idempotency_claims IN ACCESS EXCLUSIVE MODE|,
            []
          )

          send(owner, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked, 5_000
    Repo.put_dynamic_repo(repo)
    flush_sql(trace)

    try do
      request = StoreCase.idempotency_request("deadline-cancel")

      assert {:error, %Result{reason: :store_failure, admission_dispatch: :sent}} =
               Repo.transaction(fn -> Repo.rollback(Store.claim(target, request)) end)

      assert Enum.any?(flush_sql(trace), fn {query, _, sqlstate} ->
               String.contains?(query, "ash_onetime_idempotency_claims") and sqlstate == "57014"
             end)
    after
      send(blocker.pid, :release)
      Task.await(blocker, 5_000)
    end
  end

  test "invalid Repo and query budgets are refused before Store SQL", c do
    repo =
      StoreCase.start_unboxed_repo!(
        timeout: 5_000,
        telemetry_prefix: [:ash_onetime, :store_deadline]
      )

    trace = observe_sql()
    request = StoreCase.idempotency_request("budget-floor")
    target = %{c.target | dynamic_repo: repo}

    assert %Result{reason: :invalid_request, admission_dispatch: :not_started} =
             Store.claim(target, request)

    assert flush_sql(trace) == []

    assert {:ok, %Result{status: :admitted, claim: claim}} =
             Repo.transaction(fn -> Store.claim(c.target, request) end)

    flush_sql(trace)

    assert %Result{reason: :invalid_request, admission_dispatch: :not_started} =
             Store.load(c.target, claim, timeout: 5_000)

    assert flush_sql(trace) == []
  end

  test "a successful Store statement preserves the caller's tighter timeout", c do
    request = StoreCase.idempotency_request("restore-statement-timeout")

    assert {:ok, :restored} =
             Repo.transaction(fn ->
               SQL.query!(c.repo, "SET LOCAL statement_timeout = '2s'", [])

               assert %Result{status: :admitted} = Store.claim(c.target, request)
               assert %{rows: [["2s"]]} = SQL.query!(c.repo, "SHOW statement_timeout", [])
               :restored
             end)
  end

  defp audit_maintenance(c, trace) do
    {:ok, deadline} = Deadline.new([])
    %{rows: [[role]]} = SQL.query!(c.repo, "SELECT current_user", [])

    audit(:cleanup, trace, fn -> assert {:ok, _} = Store.cleanup(c.target, 10, 1) end)
    audit(:reap, trace, fn -> assert {:ok, _} = Store.reap(c.target, 10, 86_400) end)
    audit(:roll_partitions, trace, fn -> assert {:ok, _} = Store.roll_partitions(c.target, 1) end)
    audit(:held_backlog, trace, fn -> assert {:ok, _} = Store.held_backlog(c.target) end)

    audit(:processing_backlog, trace, fn ->
      assert {:ok, _} = Store.processing_backlog(c.target)
    end)

    audit(:maintenance_status, trace, fn ->
      assert {:ok, _} = Postgres.maintenance_status(c.target, deadline, 86_400, {role, []})
    end)

    audit(:maintenance_step, trace, fn ->
      assert {:ok, _, _} =
               Postgres.maintenance_step(c.target, :roll, %{months_ahead: 1}, deadline)
    end)

    audit(:maintenance_read, trace, fn ->
      assert {:ok, %{rows: [[true]]}} =
               Postgres.maintenance_read(c.target, deadline, & &1.("SELECT true", []))
    end)
  end

  defp observe_sql do
    trace = make_ref()

    :ok = :telemetry.attach(trace, @query_event, &capture_sql/4, {self(), trace})
    on_exit(fn -> :telemetry.detach(trace) end)
    trace
  end

  def capture_sql(_event, _measurements, metadata, {owner, trace}) do
    sqlstate =
      case metadata.result do
        {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> code
        _ -> nil
      end

    query = to_string(metadata.query)
    # Keep only the numeric parameter for the timeout statement in the test mailbox.
    bound =
      if String.starts_with?(query, "WITH previous AS MATERIALIZED"), do: hd(metadata.params)

    send(owner, {trace, query, bound, sqlstate})
  end

  defp audit(entry, trace, call) do
    flush_sql(trace)
    answer = call.()
    statements = flush_sql(trace)

    {armed?, count} =
      Enum.reduce(statements, {false, 0}, fn {query, bound, _sqlstate}, {armed?, count} ->
        case String.trim(query) do
          "SET LOCAL statement_timeout = " <> milliseconds ->
            assert String.to_integer(milliseconds) > 0
            {true, count}

          "WITH previous AS MATERIALIZED" <> _ ->
            assert is_integer(bound) and bound in 1..31_000
            {true, count}

          "SELECT pg_catalog.set_config('statement_timeout', $1::text, true)" ->
            {armed?, count}

          transaction
          when transaction in ["begin", "commit", "rollback", "BEGIN", "COMMIT", "ROLLBACK"] ->
            {false, count}

          work ->
            assert armed?, "#{entry} reached an unarmed statement: #{work}"
            {false, count + 1}
        end
      end)

    refute armed?
    assert count > 0, "#{entry} reached no SQL"
    answer
  end

  defp flush_sql(trace, statements \\ []) do
    receive do
      {^trace, query, bound, sqlstate} ->
        flush_sql(trace, [{query, bound, sqlstate} | statements])
    after
      0 -> Enum.reverse(statements)
    end
  end

  defp assert_native_sql_gateways do
    source = "lib/ash_onetime/store/postgres.ex" |> File.read!() |> Code.string_to_quoted!()

    {_, gateways} =
      Macro.prewalk(source, [], fn
        {kind, _, [head, [do: body]]} = function, gateways when kind in [:def, :defp] ->
          if has_native_query?(body),
            do: {function, [function_name(head) | gateways]},
            else: {function, gateways}

        node, gateways ->
          {node, gateways}
      end)

    assert Enum.sort(gateways) == [:maintenance_query, :reset_statement_timeout, :store_query]
  end

  # A guarded head nests the call under :when.
  defp function_name({:when, _, [head | _guards]}), do: function_name(head)
  defp function_name({name, _, _}), do: name

  defp has_native_query?(body) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {{:., _, [{:__aliases__, _, [:SQL]}, :query]}, _, _} = node, _ -> {node, true}
        node, found? -> {node, found?}
      end)

    found?
  end

  defp assert_sql_entry_points do
    non_sql = [
      for_repo: 1,
      for_repo: 2,
      for_repo: 3,
      held_backlog_query: 2,
      maintenance_parent_oid_cast: 0,
      routine_schema: 1,
      target: 1,
      target: 2,
      with_dynamic_repo: 2
    ]

    sql = [
      claim: 2,
      claim_committed: 3,
      cleanup: 3,
      committed_completion: 2,
      complete: 5,
      complete: 6,
      complete_external: 5,
      complete_external: 6,
      complete_external: 7,
      grant_recovery: 3,
      held_backlog: 1,
      held_backlog: 2,
      load: 3,
      lock_for_effect: 3,
      maintenance_read: 3,
      maintenance_status: 4,
      maintenance_step: 4,
      nonce_retention_deadline: 4,
      pending_recovery: 5,
      processing_backlog: 1,
      processing_backlog: 2,
      reap: 3,
      record_outcome_committed: 4,
      recovery_claim: 4,
      release: 2,
      roll_partitions: 2
    ]

    assert Enum.sort(Postgres.__info__(:functions)) == Enum.sort(sql ++ non_sql)
  end
end
