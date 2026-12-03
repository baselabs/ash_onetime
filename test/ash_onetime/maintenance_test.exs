# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.MaintenanceTest do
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
      prefixes {Application, :fetch_env!, [:ash_onetime, :maintenance_test_prefixes]}
      maintenance_role {:config, :ash_onetime, :maintenance_test_role}
    end

    maintenance do
      runner :external
    end
  end

  defmodule Duplicate do
    use AshOnetime.Install, otp_app: :ash_onetime

    install do
      repo Repo
      prefixes {Application, :fetch_env!, [:ash_onetime, :maintenance_test_prefixes]}
      maintenance_role {:config, :ash_onetime, :maintenance_test_role}
    end

    maintenance do
      runner :external
    end
  end

  defmodule FastRefresh do
    use AshOnetime.Install, otp_app: :ash_onetime

    install do
      repo Repo
      prefixes {Application, :fetch_env!, [:ash_onetime, :maintenance_test_prefixes]}
      maintenance_role {:config, :ash_onetime, :maintenance_test_role}
    end

    maintenance do
      runner :external
      every {1, :second}
      overdue_after {4, :second}
      refuse_after {12, :second}
    end
  end

  defmodule Scheduled do
    use AshOnetime.Install, otp_app: :ash_onetime

    install do
      repo Repo
      prefixes {Application, :fetch_env!, [:ash_onetime, :maintenance_test_prefixes]}
      maintenance_role {:config, :ash_onetime, :maintenance_test_role}
    end

    maintenance do
      runner :oban
      every {2, :hour}
    end
  end

  setup context do
    %{schema: schema} = StoreCase.install_store!()
    other = if context[:second_schema], do: StoreCase.install_store!().schema
    prefixes = if other, do: [schema, other], else: [schema]
    repo = StoreCase.start_unboxed_repo!()
    previous = Repo.put_dynamic_repo(repo)
    %{rows: [[role]]} = SQL.query!(repo, "SELECT current_user", [])
    Application.put_env(:ash_onetime, :maintenance_test_prefixes, prefixes)
    Application.put_env(:ash_onetime, :maintenance_test_role, role)

    on_exit(fn ->
      Application.delete_env(:ash_onetime, :maintenance_test_prefixes)
      Application.delete_env(:ash_onetime, :maintenance_test_role)
    end)

    on_exit(fn -> Repo.put_dynamic_repo(previous) end)
    %{schema: schema, other: other, repo: repo}
  end

  test "runs the requested steps in canonical order and reports each with telemetry", c do
    prefix = c.schema
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:ash_onetime, :maintenance, :step],
        fn _, measures, meta, pid ->
          send(pid, {meta.step, meta.prefix, measures.duration})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %Report{schemas: [%{prefix: ^prefix, steps: steps}]}} =
             Maintenance.run(Declared, prefixes: [prefix], steps: [:prune, :cleanup, :roll])

    assert Enum.map(steps, &{&1.step, &1.outcome}) == [roll: :ok, cleanup: :ok, prune: :ok]
    assert_received {:roll, ^prefix, elapsed} when elapsed >= 0
    assert_received {:cleanup, ^prefix, _}
    assert_received {:prune, ^prefix, _}
    refute_received {:reap, ^prefix, _}

    assert {:error, %Report{error: %Error{code: :invalid_option}, schemas: []}} =
             Maintenance.run(Declared, steps: [:unknown])
  end

  test "enumeration errors stop a run and an individual schema failure does not", c do
    Application.put_env(:ash_onetime, :maintenance_test_prefixes, :invalid)

    assert {:error, %Report{error: %Error{code: :prefix_enumeration_failed}, schemas: []}} =
             Maintenance.run(Declared)

    prefix = c.schema
    Application.put_env(:ash_onetime, :maintenance_test_prefixes, ["missing_ledger", prefix])

    assert {:error, %Report{schemas: [missing, healthy]}} =
             Maintenance.run(Declared, steps: [:reap])

    assert %{prefix: "missing_ledger", steps: [%{outcome: {:error, %Error{}}}]} = missing
    assert %{prefix: ^prefix, steps: [%{outcome: :ok}]} = healthy
  end

  @tag :maintenance_budget_floor
  test "validates the whole-call budget before checkout and refuses nested maintenance", c do
    target = Postgres.for_repo(Repo, c.schema)

    assert {:error, %Report{error: %Error{code: :invalid_request}}} =
             Maintenance.run(Declared, timeout: 5_000)

    assert {:error, %Error{code: :invalid_request}} = Maintenance.status(Declared, timeout: 5_000)
    assert %Result{reason: :invalid_request} = Store.held_backlog(target, timeout: 5_000)
    assert %Result{reason: :invalid_request} = Store.processing_backlog(target, timeout: 5_000)

    assert {:ok, :nested} =
             Repo.transaction(fn ->
               assert {:error, %Report{error: %Error{code: :in_transaction}}} =
                        Maintenance.run(Declared)

               :nested
             end)
  end

  @tag :maintenance_registration
  test "enforced admission binds the actual Repo instance and a live schema registration", c do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    on_exit(fn -> Application.put_env(:ash_onetime, :enforce_maintenance, false) end)

    request = StoreCase.idempotency_request("registration")
    target = Postgres.for_repo(Repo, c.schema)
    bound = Postgres.for_repo(Repo, c.schema, install: Declared)

    assert %Result{reason: :maintenance_undeclared} = Store.claim(target, request)

    assert %Result{reason: :maintenance_undeclared} =
             Postgres.claim_committed(target, request, [])

    assert %Result{reason: :maintenance_undeclared} = Store.claim_committed(bound, request)

    assert {:ok, pid} = Install.start_link(Declared)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    assert {:error, %Error{code: :install_mismatch}} = Install.start_link(Duplicate)
    assert {:ok, %Status{ready?: true, refused?: false}} = Maintenance.status(Declared)
    assert Maintenance.ready?(Declared)

    foreign = Postgres.for_repo(Repo, "other_ledger", install: Declared)
    assert %Result{reason: :maintenance_undeclared} = Postgres.claim(foreign, request)

    wrong_install = Postgres.for_repo(Repo, c.schema, install: Duplicate)
    assert %Result{reason: :install_mismatch} = Postgres.claim(wrong_install, request)

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, :invalid)
    assert {:error, %Error{code: :prefix_enumeration_failed}} = Install.refresh(Declared)
    assert %Result{reason: :not_in_transaction} = Store.claim(bound, request)

    :ok = GenServer.stop(pid)
    assert %Result{reason: :maintenance_undeclared} = Store.claim(bound, request)
  end

  test "refresh publishes retention gauges only for a verified observation", c do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    on_exit(fn -> Application.put_env(:ash_onetime, :enforce_maintenance, false) end)

    prefix = c.schema
    capture_retention_events()
    assert {:ok, pid} = Install.start_link(Declared)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    assert_received {:retention, %{prefix: ^prefix}, %{available: 1, default_rows: 0}}

    for store <- [:idempotency, :nonce] do
      assert_received {:retention, %{prefix: ^prefix, store: ^store},
                       %{eligible: 0, eligible_capped: 0, oldest_overdue_seconds: 0}}
    end

    sql =
      ~s|CREATE POLICY status_unavailable ON "#{prefix}".ash_onetime_nonce_claims AS RESTRICTIVE TO PUBLIC USING (false)|

    SQL.query!(c.repo, sql, [])
    assert :ok = Install.refresh(Declared)
    assert_received {:retention, %{prefix: ^prefix}, %{available: 0} = failure}
    assert failure == %{available: 0}
    refute_received {:retention, %{prefix: ^prefix, store: _}, _}

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, :invalid)
    assert {:error, %Error{code: :prefix_enumeration_failed}} = Install.refresh(Declared)
    assert_received {:retention, %{prefix: ^prefix}, %{available: 0}}
    refute_received {:retention, %{prefix: ^prefix, store: _}, _}
  end

  test "failed startup publishes availability with the scope it can identify", c do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    on_exit(fn -> Application.put_env(:ash_onetime, :enforce_maintenance, false) end)
    capture_retention_events()

    prefix = c.schema
    Application.put_env(:ash_onetime, :maintenance_test_prefixes, :invalid)
    assert {:error, %Error{code: :prefix_enumeration_failed}} = Install.start_link(Declared)
    assert_received {:retention, %{install: Declared, prefix: nil}, %{available: 0}}

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, [prefix])
    Repo.put_dynamic_repo(Module.concat(__MODULE__, UnstartedRepo))
    assert {:error, %Error{code: :checkout_unavailable}} = Install.start_link(Declared)
    assert_received {:retention, %{install: Declared, prefix: ^prefix}, %{available: 0}}
    refute_received {:retention, %{install: Declared, store: _}, _}
  end

  test "failed refresh publishes availability for current and newly declared schemas", c do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    on_exit(fn -> Application.put_env(:ash_onetime, :enforce_maintenance, false) end)

    first = c.schema
    %{schema: second} = StoreCase.install_store!()
    assert {:ok, declared} = Install.start_link(Declared)
    on_exit(fn -> if Process.alive?(declared), do: GenServer.stop(declared) end)

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, [second])
    assert {:ok, duplicate} = Install.start_link(Duplicate)
    on_exit(fn -> if Process.alive?(duplicate), do: GenServer.stop(duplicate) end)
    capture_retention_events()

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, [first, second])
    assert {:error, %Error{code: :install_mismatch}} = Install.refresh(Declared)
    assert_received {:retention, %{install: Declared, prefix: ^first}, %{available: 0}}
    assert_received {:retention, %{install: Declared, prefix: ^second}, %{available: 0}}
    refute_received {:retention, %{install: Declared, store: _}, _}
  end

  @tag :maintenance_verdict_expiry
  test "refresh registers schema additions and refuses when its last verified verdict expires",
       c do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    on_exit(fn -> Application.put_env(:ash_onetime, :enforce_maintenance, false) end)
    Application.put_env(:ash_onetime, :maintenance_test_prefixes, [])

    target = Postgres.for_repo(Repo, c.schema, install: FastRefresh)
    request = StoreCase.idempotency_request("refresh")
    assert {:ok, pid} = Install.start_link(FastRefresh)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    assert %Result{reason: :maintenance_undeclared} = Store.claim(target, request)

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, [c.schema])

    SQL.query!(
      c.repo,
      ~s|UPDATE "#{c.schema}".ash_onetime_maintenance_runs SET installed_at = clock_timestamp() - interval '2 seconds' WHERE step = 'install'|,
      []
    )

    assert :ok = Install.refresh(FastRefresh)
    assert %Result{reason: :not_in_transaction} = Store.claim(target, request)

    Application.put_env(:ash_onetime, :maintenance_test_prefixes, :unavailable)
    assert {:error, %Error{code: :prefix_enumeration_failed}} = Install.refresh(FastRefresh)
    assert %Result{reason: :not_in_transaction} = Store.claim(target, request)

    [{^pid, {FastRefresh, verdict}}] =
      Registry.lookup(AshOnetime.Install.Registry, {Repo, c.repo, c.schema})

    Process.sleep(max(verdict.expires_at - System.monotonic_time(:millisecond), 0) + 10)
    assert %Result{reason: :maintenance_unverified} = Store.claim(target, request)
  end

  test "readiness and refusal are based on the recorded installation time", c do
    for {interval, refused?} <- [{"3 hours", false}, {"8 days", true}] do
      SQL.query!(
        c.repo,
        ~s|UPDATE "#{c.schema}".ash_onetime_maintenance_runs SET installed_at = clock_timestamp() - $1::text::interval WHERE step = 'install'|,
        [interval]
      )

      assert {:ok, %Status{ready?: false, refused?: ^refused?, reasons: reasons}} =
               Maintenance.status(Declared)

      assert :step_overdue in reasons
    end

    assert {:ok, %Report{}} = Maintenance.run(Declared)
    assert {:ok, %Status{ready?: true, refused?: false}} = Maintenance.status(Declared)
  end

  test "Oban merges one schedule and distinguishes scheduler, queue and web nodes" do
    alias AshOnetime.Oban, as: Scheduling
    alias AshOnetime.Oban.MaintenanceWorker
    alias AshOnetime.Test, as: MaintenanceTest

    base = [repo: Repo, queues: [mailer: 3]]
    config = Scheduling.config([Scheduled, Scheduled, Declared], base)
    assert config[:queues][:mailer] == 3
    assert config[:queues][:ash_onetime_maintenance] == 1
    assert Scheduling.config([Scheduled], config) == config
    assert :ok = MaintenanceTest.assert_maintenance_configured(Scheduled, config)

    assert :ok =
             MaintenanceTest.assert_maintenance_configured(
               Scheduled,
               Keyword.put(base, :peer, false)
             )

    assert :ok =
             MaintenanceTest.assert_maintenance_configured(Scheduled,
               repo: Repo,
               peer: false,
               queues: false
             )

    assert_raise ArgumentError, ~r/can lead/, fn ->
      MaintenanceTest.assert_maintenance_configured(Scheduled, base)
    end

    assert_raise ArgumentError, ~r/must be able to lead/, fn ->
      MaintenanceTest.assert_maintenance_configured(Scheduled, Keyword.put(config, :peer, false))
    end

    assert :ok = MaintenanceWorker.perform(%Oban.Job{args: %{"install" => inspect(Scheduled)}})

    assert {:discard, :invalid_install} =
             MaintenanceWorker.perform(%Oban.Job{args: %{"install" => "Unknown"}})
  end

  test "install boots with a five-second statement cap and names an invalid cap" do
    Application.put_env(:ash_onetime, :enforce_maintenance, true)
    previous = Application.fetch_env(:ash_onetime, :maintenance_statement_timeout_ms)

    on_exit(fn ->
      Application.put_env(:ash_onetime, :enforce_maintenance, false)

      case previous do
        {:ok, cap} -> Application.put_env(:ash_onetime, :maintenance_statement_timeout_ms, cap)
        :error -> Application.delete_env(:ash_onetime, :maintenance_statement_timeout_ms)
      end
    end)

    Application.put_env(:ash_onetime, :maintenance_statement_timeout_ms, 5_000)
    assert {:ok, pid} = Install.start_link(Declared)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    assert :ok = GenServer.stop(pid)

    Application.put_env(:ash_onetime, :maintenance_statement_timeout_ms, 0)

    assert {:error, %Error{code: :invalid_request, message: message}} =
             Install.start_link(Declared)

    assert message =~ "maintenance_statement_timeout_ms"
  end

  @tag :maintenance_step_lock_mutation
  @tag :second_schema
  # Each schema pass ends by the install's 65 s run budget, so four two-schema runs are
  # bounded by the product rather than by the runner.
  @tag timeout: 4 * 2 * 65_000
  test "each maintenance lock skips only its step and schema while held", c do
    # Start with cleanup, which had no step lock before orchestration took these keys.
    classes = [
      cleanup: 1_095_713_612,
      roll: 1_095_717_452,
      reap: 1_095_717_441,
      prune: 1_095_716_946
    ]

    successful = [roll: :ok, cleanup: :ok, reap: :ok, prune: :ok]

    for {step, class} <- classes do
      # The key stays held until the run replies, so a run that queued on it could never
      # reply; it shows instead as a waiter that this transaction blocks.
      assert {:ok, :checked} =
               Repo.transaction(
                 fn ->
                   assert %{rows: [[true]]} =
                            SQL.query!(
                              c.repo,
                              "SELECT pg_try_advisory_xact_lock($1::integer, $2::text::regclass::oid::integer)",
                              [class, ~s("#{c.schema}".ash_onetime_response_payloads)]
                            )

                   runner =
                     Task.async(fn ->
                       Repo.put_dynamic_repo(c.repo)
                       Maintenance.run(Declared)
                     end)

                   reply = await_without_lock_wait(runner, c.repo, class, c.schema)
                   assert {:ok, %Report{schemas: [held, free]}} = reply
                   assert held.prefix == c.schema
                   assert free.prefix == c.other
                   outcomes = Enum.map(held.steps, &{&1.step, &1.outcome})
                   assert outcomes == Keyword.replace!(successful, step, :skipped)
                   assert Enum.map(free.steps, &{&1.step, &1.outcome}) == successful
                   skipped = Enum.find(held.steps, &(&1.step == step))
                   assert skipped.counts == %{}
                   assert skipped.refusals == %{}
                   :checked
                 end,
                 timeout: :infinity
               )
    end
  end

  @tag :maintenance_parent_oid_cast_mutation
  test "the maintenance lock cast preserves high unsigned parent OIDs", %{repo: repo} do
    sql = """
    SELECT #{Postgres.maintenance_parent_oid_cast()}
    FROM (VALUES (1, 4294967295::oid), (2, 2147483648::oid)) AS parent(ordinal, oid)
    ORDER BY parent.ordinal
    """

    assert {:ok, %{rows: [[-1], [-2_147_483_648]]}} = SQL.query(repo, sql, [])
  end

  defp await_without_lock_wait(runner, repo, class, prefix) do
    case Task.yield(runner, 50) do
      {:ok, reply} ->
        reply

      nil ->
        if step_lock_waiter?(repo, class, prefix) do
          Task.shutdown(runner, :brutal_kill)
          :waited_on_held_lock
        else
          await_without_lock_wait(runner, repo, class, prefix)
        end
    end
  end

  defp step_lock_waiter?(repo, class, prefix) do
    %{rows: [[waiting?]]} =
      SQL.query!(
        repo,
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks AS waiting
          WHERE waiting.locktype = 'advisory' AND waiting.objsubid = 2 AND NOT waiting.granted
            AND waiting.classid = $1::integer::oid
            AND waiting.objid = $2::text::regclass::oid
            AND pg_backend_pid() = ANY(pg_blocking_pids(waiting.pid))
        )
        """,
        [class, ~s("#{prefix}".ash_onetime_response_payloads)]
      )

    waiting?
  end

  defp capture_retention_events do
    handler = make_ref()
    event = [:ash_onetime, :maintenance, :retention]

    :ok =
      :telemetry.attach_many(
        handler,
        [event, event ++ [:store]],
        fn _, measures, meta, pid ->
          send(pid, {:retention, meta, measures})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end
