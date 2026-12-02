# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.BoundaryContentionTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Boundary
  alias AshOnetime.Test.{RealConnection, Repo}
  alias AshOnetime.Test.Support.BoundaryResource
  alias Ecto.Adapters.SQL

  @writers 12
  @max_retries 40

  defp unique_tenant(prefix),
    do: "#{prefix}-#{System.system_time()}-#{System.unique_integer([:positive])}"

  defp spawn_append(tenant, query, cutoff, facts) do
    parent = self()

    Task.async(fn ->
      result = append_in_transaction(tenant, query, cutoff, facts)
      send(parent, {self(), result})
      result
    end)
  end

  defp append_in_transaction(tenant, query, cutoff, facts) do
    RealConnection.with_connection(fn ->
      Repo.transaction(fn ->
        Boundary.append_if(BoundaryResource, query, cutoff, facts, tenant: tenant)
      end)
    end)
  end

  @tag :boundary_read_snapshot_mutation
  test "a commit after the page query cannot advance the read cutoff" do
    tenant = unique_tenant("boundary-read-snapshot")
    tag = "cart:snapshot"
    query = {:tag, tag}
    facts = [%{type: "hold", tags: [tag]}]
    writer = self()
    barrier = make_ref()

    RealConnection.with_connection(fn ->
      assert {:ok, {:ok, [%{seq: first_seq}]}} =
               Repo.transaction(fn ->
                 Boundary.append_if(BoundaryResource, query, 0, facts, tenant: tenant)
               end)

      reader =
        Task.async(fn ->
          reader = self()

          # Ecto emits this event after PostgreSQL returns the page, before the read resumes.
          :ok =
            :telemetry.attach(
              barrier,
              Repo.config()[:telemetry_prefix] ++ [:query],
              fn
                _, _, %{params: [^tenant, ^tag, 1], result: {:ok, _}}, _ when self() == reader ->
                  send(writer, {barrier, :page_read})

                  receive do
                    {^barrier, :writer_committed} -> :ok
                  after
                    10_000 -> send(writer, {barrier, :timed_out})
                  end

                _, _, _, _ ->
                  :ok
              end,
              nil
            )

          try do
            RealConnection.with_connection(fn ->
              Boundary.read(BoundaryResource, query, tenant: tenant, limit: 1)
            end)
          after
            :telemetry.detach(barrier)
          end
        end)

      assert_receive {^barrier, :page_read}, 10_000

      assert {:ok, {:ok, [%{seq: second_seq}]}} =
               Repo.transaction(fn ->
                 Boundary.append_if(BoundaryResource, query, first_seq, facts, tenant: tenant)
               end)

      send(reader.pid, {barrier, :writer_committed})
      assert {:ok, %{facts: [%{seq: ^first_seq}], cutoff: cutoff}} = Task.await(reader, 10_000)
      refute_received {^barrier, :timed_out}
      assert cutoff == first_seq

      assert {:ok, {:error, {:context_changed, ^second_seq}}} =
               Repo.transaction(fn ->
                 Boundary.append_if(BoundaryResource, query, cutoff, facts, tenant: tenant)
               end)
    end)
  end

  @tag boundary_check_mutation: true
  test "overlapping contexts admit exactly one append per read epoch" do
    tenant = unique_tenant("boundary-overlap")
    query = {:all, [tag: "cart:overlap", type: "hold"]}

    tasks =
      for index <- 1..@writers do
        facts = [%{type: "hold", tags: ["cart:writer#{index}", "cart:overlap"]}]
        spawn_append(tenant, query, 0, facts)
      end

    results = Enum.map(tasks, &Task.await(&1, 10_000))

    {admitted, refused} =
      Enum.reduce(results, {0, 0}, fn
        {:ok, {:ok, [_fact]}}, {a, r} -> {a + 1, r}
        {:ok, {:error, {:context_changed, _seq}}}, {a, r} -> {a, r + 1}
        other, {_a, _r} -> flunk("unexpected append result: #{inspect(other)}")
      end)

    assert admitted == 1
    assert refused == @writers - 1

    assert {:ok, %{facts: [fact], cutoff: cutoff}} =
             RealConnection.with_connection(fn ->
               Boundary.read(BoundaryResource, query, tenant: tenant)
             end)

    assert cutoff == fact.seq
  end

  test "disjoint contexts never block; a blocked writer refuses only after the holder commits" do
    tenant = unique_tenant("boundary-disjoint")

    parent = self()

    holder =
      Task.async(fn ->
        RealConnection.with_connection(fn ->
          {:ok, holder_result} =
            Repo.transaction(fn ->
              # Appends, then holds the transaction (and the tag's advisory
              # lock) open until released.
              {:ok, _} =
                Boundary.append_if(
                  BoundaryResource,
                  {:tag, "cart:held"},
                  0,
                  [
                    %{type: "hold", tags: ["cart:held"]}
                  ],
                  tenant: tenant
                )

              send(parent, {:holder_locking, self()})

              receive do
                :release -> :ok
              end
            end)

          holder_result
        end)
      end)

    assert_receive {:holder_locking, holder_task} when is_pid(holder_task), 5_000

    tasks =
      for index <- 1..@writers do
        tag = "cart:free#{index}"
        spawn_append(tenant, {:tag, tag}, 0, [%{type: "hold", tags: [tag]}])
      end

    # Writers on disjoint tags complete while the holder's transaction is open.
    Enum.each(tasks, fn task ->
      assert {:ok, {:ok, [_fact]}} = Task.await(task, 5_000)
    end)

    # A writer on the HELD tag blocks while the holder's fact is uncommitted —
    # its check cannot miss the holder's append (no phantom admission) — and
    # refuses once the holder commits.
    blocked = spawn_append(tenant, {:tag, "cart:held"}, 0, [%{type: "hold", tags: ["cart:held"]}])
    blocked_pid = blocked.pid
    refute_receive {^blocked_pid, _result}, 300

    send(holder_task, :release)
    assert {:ok, {:error, {:context_changed, changed_to}}} = Task.await(blocked, 5_000)
    assert :ok = Task.await(holder, 5_000)

    assert {:ok, %{facts: [fact]}} =
             RealConnection.with_connection(fn ->
               Boundary.read(BoundaryResource, {:tag, "cart:held"}, tenant: tenant)
             end)

    assert changed_to == fact.seq
  end

  test "writers of one context commit in seq order" do
    tenant = unique_tenant("boundary-order")
    tag = "cart:order"

    tasks =
      for index <- 1..@writers do
        Task.async(fn -> retry_append(index, tenant, tag) end)
      end

    admissions =
      tasks
      |> Enum.map(&Task.await(&1, 20_000))
      |> Enum.sort_by(& &1.seq)

    seqs = Enum.map(admissions, & &1.seq)
    assert length(Enum.uniq(seqs)) == @writers

    RealConnection.with_connection(fn ->
      # Each later writer must see its predecessor committed in the snapshot it
      # took before committing. Task wakeups can arrive in any order.
      admissions
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [prior, current] ->
        %{rows: [[visible?]]} =
          SQL.query!(
            Repo,
            "SELECT pg_visible_in_snapshot($1::text::xid8, $2::text::pg_snapshot)",
            [prior.xid, current.snapshot]
          )

        assert visible?, "seq #{prior.seq} was still in flight when seq #{current.seq} appended"
      end)

      assert {:ok, %{facts: facts}} =
               Boundary.read(BoundaryResource, {:tag, tag}, tenant: tenant, limit: 1000)

      assert Enum.map(facts, & &1.seq) == Enum.reverse(seqs)
    end)
  end

  # One checkout carries the whole retry loop: a back-to-back second checkout
  # in one process races the ownership manager's teardown (see RealConnection's
  # moduledoc), so re-checking-out per retry is not an option.
  defp retry_append(round, tenant, tag) do
    RealConnection.with_connection(fn ->
      retry_round(round, tenant, tag, 0)
    end)
  end

  defp retry_round(round, tenant, tag, attempts) when attempts < @max_retries do
    {:ok, %{cutoff: cutoff}} = Boundary.read(BoundaryResource, {:tag, tag}, tenant: tenant)

    case Repo.transaction(fn -> append_with_snapshot(round, tenant, tag, cutoff) end) do
      {:ok, {:ok, receipt}} ->
        receipt

      {:ok, {:error, {:context_changed, _}}} ->
        retry_round(round, tenant, tag, attempts + 1)

      other ->
        exit({:unexpected_append_result, other})
    end
  end

  defp retry_round(_round, _tenant, _tag, _attempts), do: exit(:retry_exhausted)

  defp append_with_snapshot(round, tenant, tag, cutoff) do
    case Boundary.append_if(
           BoundaryResource,
           {:tag, tag},
           cutoff,
           [%{type: "hold:#{round}", tags: [tag]}],
           tenant: tenant
         ) do
      {:ok, [%{seq: seq}]} ->
        %{rows: [[xid, snapshot]]} =
          SQL.query!(Repo, "SELECT pg_current_xact_id()::text, pg_current_snapshot()::text", [])

        {:ok, %{seq: seq, xid: xid, snapshot: snapshot}}

      other ->
        other
    end
  end

  @tag :boundary_key_space_mutation
  test "boundary appends hold the pair and packed bigint keys" do
    tenant = unique_tenant("boundary-key-space")

    RealConnection.with_connection(fn ->
      # A negative tag hash proves its low bits do not overwrite the tenant's high bits.
      %{rows: [[tag]]} =
        SQL.query!(
          Repo,
          """
          SELECT 'cart:key' || candidate FROM generate_series(1, 100) AS candidate
          WHERE hashtext('cart:key' || candidate) < 0
          LIMIT 1
          """,
          []
        )

      assert {:ok, :checked} =
               Repo.transaction(fn ->
                 assert {:ok, [_fact]} =
                          Boundary.append_if(
                            BoundaryResource,
                            {:tag, tag},
                            0,
                            [%{type: "hold", tags: [tag]}],
                            tenant: tenant
                          )

                 assert %{rows: [[true, true, 1], [true, true, 2]]} =
                          SQL.query!(
                            Repo,
                            """
                            SELECT classid = hashtext($1::text)::oid,
                                   objid = hashtext($2::text)::oid, objsubid
                            FROM pg_locks
                            WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted
                            ORDER BY objsubid
                            """,
                            [tenant, tag]
                          )

                 :checked
               end)
    end)
  end

  @tag :boundary_legacy_lock_mutation
  test "an append waits for a legacy writer and sees its committed fact" do
    tenant = unique_tenant("boundary-legacy")
    tag = "cart:legacy"
    query = {:tag, tag}
    facts = [%{type: "hold", tags: [tag]}]

    {task, legacy_seq} =
      RealConnection.with_connection(fn ->
        {:ok, result} =
          Repo.transaction(fn ->
            SQL.query!(
              Repo,
              "SELECT pg_advisory_xact_lock(hashtext($1::text), hashtext($2::text))",
              [tenant, tag]
            )

            %{rows: [[legacy_seq]]} =
              SQL.query!(
                Repo,
                """
                INSERT INTO boundary_example_facts (tenant, type, tags)
                VALUES ($1, 'hold', $2::text[]) RETURNING seq
                """,
                [tenant, [tag]]
              )

            task = spawn_append(tenant, query, 0, facts)
            assert await_legacy_wait(tenant, tag, task.pid, 250) == :waiting
            {task, legacy_seq}
          end)

        result
      end)

    assert {:ok, {:error, {:context_changed, ^legacy_seq}}} = Task.await(task, 5_000)
  end

  defp await_legacy_wait(_tenant, _tag, _writer, 0), do: :wait_not_observed

  defp await_legacy_wait(tenant, tag, writer, attempts) do
    %{rows: [[waiting?]]} =
      SQL.query!(
        Repo,
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks AS waiting
          WHERE waiting.locktype = 'advisory' AND waiting.objsubid = 2 AND NOT waiting.granted
            AND waiting.classid = hashtext($1::text)::oid AND waiting.objid = hashtext($2::text)::oid
            AND pg_backend_pid() = ANY(pg_blocking_pids(waiting.pid))
            AND NOT EXISTS (
              SELECT 1 FROM pg_locks AS held
              WHERE held.pid = waiting.pid AND held.locktype = 'advisory'
                AND held.objsubid = 1 AND held.granted
            )
        )
        """,
        [tenant, tag]
      )

    if waiting? do
      :waiting
    else
      receive do
        {^writer, result} -> {:completed, result}
      after
        20 -> await_legacy_wait(tenant, tag, writer, attempts - 1)
      end
    end
  end
end
