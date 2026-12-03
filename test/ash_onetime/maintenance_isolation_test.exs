# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.MaintenanceIsolationTest do
  use ExUnit.Case, async: false

  alias AshOnetime.{Error, Install, Maintenance, Store}
  alias AshOnetime.Maintenance.{Report, Status}
  alias AshOnetime.Store.{Postgres, Result}
  alias AshOnetime.Test.{Repo, StoreCase}
  alias Ecto.Adapters.SQL

  defmodule Declared do
    use AshOnetime.Install, otp_app: :ash_onetime

    install do
      repo Repo
      prefixes {Application, :fetch_env!, [:ash_onetime, :maintenance_isolation_prefixes]}
      maintenance_role {:config, :ash_onetime, :maintenance_isolation_role}
    end

    maintenance do
      runner :external
    end
  end

  setup do
    %{schema: schema} = StoreCase.install_store!()
    repo = StoreCase.start_unboxed_repo!()
    Repo.put_dynamic_repo(repo)
    %{rows: [[role]]} = SQL.query!(repo, "SELECT current_user", [])
    Application.put_env(:ash_onetime, :maintenance_isolation_role, role)
    Application.put_env(:ash_onetime, :enforce_maintenance, true)

    on_exit(fn ->
      Application.delete_env(:ash_onetime, :maintenance_isolation_prefixes)
      Application.delete_env(:ash_onetime, :maintenance_isolation_role)
      Application.put_env(:ash_onetime, :enforce_maintenance, false)
    end)

    %{schema: schema, repo: repo}
  end

  test "refresh and live status isolate an unmigrated schema from healthy schemas", c do
    missing = c.schema <> "_waiting"
    %{schema: second} = StoreCase.install_store!()
    prefixes [c.schema, second]
    start_install!()

    SQL.query!(c.repo, ~s|CREATE SCHEMA "#{missing}"|, [])
    on_exit(fn -> SQL.query!(c.repo, ~s|DROP SCHEMA "#{missing}"|, []) end)
    prefixes [missing, c.schema, second]

    request = StoreCase.idempotency_request("waiting-for-registration")

    assert %Result{reason: :maintenance_undeclared} = Store.claim(target(missing), request)
    assert :ok = Install.refresh(Declared)
    assert %Result{reason: :maintenance_unverified} = Store.claim(target(missing), request)

    assert {:ok, %Status{ready?: false, refused?: true, schemas: [bad, first, last]}} =
             Maintenance.status(Declared)

    assert %{prefix: ^missing, reasons: [:maintenance_unverified, :maintenance_not_installed]} =
             bad

    prefix = c.schema
    assert %{prefix: ^prefix, ready?: true} = first
    assert %{prefix: ^second, ready?: true} = last
    refute Maintenance.ready?(Declared)
    assert_admitted(c.schema, "healthy-a")
    assert_admitted(second, "healthy-b")
  end

  test "a named Repo restart resumes admission with the live cached registration", c do
    name = Module.concat(__MODULE__, RestartedRepo)
    old = StoreCase.start_unboxed_repo!(name: name)
    Repo.put_dynamic_repo(name)
    prefixes [c.schema]
    start_install!()
    assert_admitted(c.schema, "before-restart")

    assert :ok = GenServer.stop(old)

    assert %Result{reason: :maintenance_unverified} =
             Store.claim(target(c.schema), StoreCase.idempotency_request("repo-down"))

    restarted = StoreCase.start_unboxed_repo!(name: name)
    assert restarted != old
    assert_admitted(c.schema, "after-restart")

    assert {:ok, %Result{status: :admitted}} =
             Repo.transaction(fn ->
               by_pid = %{target(c.schema) | dynamic_repo: restarted}
               Store.claim(by_pid, StoreCase.idempotency_request("by-pid-after-restart"))
             end)
  end

  # A schema's statement bound is its budget less the 5 s client headroom. Every maintenance
  # routine pins lock_timeout to 5 s and starts its lock wait after its own trust pass, so
  # 10 s is the largest budget whose bound always ends the held schema's wait first. A
  # run-wide deadline would leave the next schema under the headroom at any budget, so the
  # next schema gets the whole 5 s bound for its own work.
  @exhausting_budget 10_000

  test "an exhausted schema leaves a fresh run and status budget for the following schema", c do
    %{schema: next} = StoreCase.install_store!()
    slow = c.schema
    prefixes [slow, next]
    start_install!()

    with_payload_lock(c.repo, slow, fn ->
      assert {:error, %Report{schemas: [timed_out, healthy]}} =
               Maintenance.run(Declared, steps: [:roll], timeout: @exhausting_budget)

      assert %{
               prefix: ^slow,
               steps: [%{outcome: {:error, %Error{code: :maintenance_timeout}}}]
             } = timed_out

      assert %{prefix: ^next, steps: [%{outcome: :ok}]} = healthy

      assert {:ok, %Status{ready?: false, refused?: true, schemas: [unverified, verified]}} =
               Maintenance.status(Declared, timeout: @exhausting_budget)

      assert %{prefix: ^slow, reasons: [:maintenance_unverified, :maintenance_timeout]} =
               unverified

      assert %{prefix: ^next, ready?: true, refused?: false} = verified
      assert :ok = Install.refresh(Declared)

      # No SQL is attempted by this outside-transaction probe. Reaching the
      # transaction guard proves the previous verdict still authorizes the schema.
      assert %Result{reason: :not_in_transaction} =
               Store.claim(target(slow), StoreCase.idempotency_request("still-verified"))

      assert_admitted(next, "healthy-during-timeout")
    end)
  end

  defp prefixes(values),
    do: Application.put_env(:ash_onetime, :maintenance_isolation_prefixes, values)

  defp start_install! do
    assert {:ok, pid} = Install.start_link(Declared)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  defp target(prefix), do: Postgres.for_repo(Repo, prefix, install: Declared)

  defp assert_admitted(prefix, label) do
    request = StoreCase.idempotency_request(label)

    assert {:ok, %Result{status: :admitted}} =
             Repo.transaction(fn -> Store.claim(target(prefix), request) end)
  end

  defp with_payload_lock(repo, prefix, callback) do
    owner = self()

    blocker =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.transaction(
          fn ->
            SQL.query!(
              repo,
              ~s|LOCK TABLE "#{prefix}".ash_onetime_response_payloads IN ACCESS EXCLUSIVE MODE|,
              []
            )

            send(owner, :payload_locked)

            receive do
              :release -> :ok
            end
          end,
          timeout: :infinity
        )
      end)

    try do
      assert_receive :payload_locked, 5_000
      callback.()
    after
      send(blocker.pid, :release)
      Task.await(blocker, 5_000)
    end
  end
end
