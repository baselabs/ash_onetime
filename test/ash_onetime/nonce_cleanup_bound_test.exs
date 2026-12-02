# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.NonceCleanupBoundTest do
  use AshOnetime.Test.StoreCase, async: false

  alias AshOnetime.{Error, Transaction, Verified, Window}

  setup_all do
    installation = install_store!()
    {:ok, prefix: installation.schema}
  end

  @tag nonce_admission_swept_mutation: true
  test "a proof whose claim cleanup removed early is refused, not admitted again", %{
    prefix: prefix,
    target: target
  } do
    # The acceptance clock trails the database clock: the proof is still inside max_age,
    # its cleanup deadline is the database time, and its stored deadline is only the
    # safety floor past that time. The bound starts at install time, before the deadline.
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])
    issued = DateTime.add(now, -deadline_offset(), :second)
    Clock.freeze(issued)
    options = options(prefix, "swept-replay", issued)
    assert {:ok, :ok} = spend(options)
    age_rows(prefix, 2)

    assert {:ok, %{nonce: 1}} = Store.cleanup(target, 100)
    assert count(prefix) == 0

    assert {:ok, {:error, %Error{code: :invalid_nonce_window}}} = spend(options)
    assert count(prefix) == 0
  end

  @tag nonce_swept_collision_mutation: true
  test "a proof at or before the bound whose claim remains is a collision", %{
    prefix: prefix,
    target: target
  } do
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])
    issued = DateTime.add(now, -deadline_offset(), :second)
    Clock.freeze(issued)
    options = options(prefix, "swept-collision", issued)
    assert {:ok, :ok} = spend(options)

    assert {:ok, %{nonce: 0}} = Store.cleanup(target, 100)
    assert DateTime.compare(bound(prefix), now) != :lt
    assert count(prefix) == 1

    assert {:ok, {:error, %Error{code: :nonce_already_used}}} = spend(options)
  end

  test "a fresh proof is admitted after cleanup moves the bound", %{
    prefix: prefix,
    target: target
  } do
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])
    Clock.freeze(now)
    assert {:ok, %{nonce: 0}} = Store.cleanup(target, 100)
    assert DateTime.compare(bound(prefix), now) == :eq

    assert {:ok, :ok} = spend(options(prefix, "fresh-after-cleanup", now))
    assert count(prefix) == 1
  end

  @tag nonce_cleanup_bound_advance_mutation: true
  test "cleanup moves the bound forward on an empty batch", %{prefix: prefix, target: target} do
    before = bound(prefix)
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])

    assert {:ok, %{nonce: 0}} = Store.cleanup(target, 100)
    advanced = bound(prefix)
    assert DateTime.compare(advanced, before) == :gt
    assert DateTime.compare(advanced, now) == :eq
  end

  @tag installed_nonce_cleanup_bound_mutation: true
  test "a store without the nonce cleanup bound refuses admission as an install mismatch", %{
    prefix: prefix,
    target: target
  } do
    SQL.query!(
      Repo,
      ~s(ALTER TABLE "#{prefix}".ash_onetime_nonce_cleanup_bound RENAME TO displaced_bound),
      []
    )

    assert {:ok, %Result{status: :failure, reason: :install_mismatch}} =
             Repo.transaction(fn -> Store.claim(target, idempotency_request("no-bound")) end)
  end

  # Seconds from issuance to the cleanup deadline for `options/3`.
  defp deadline_offset, do: 664 + Window.cleanup_skew_margin_seconds()

  defp age_rows(prefix, elapsed) do
    SQL.query!(
      Repo,
      """
      UPDATE "#{prefix}".ash_onetime_nonce_claims
      SET issued_at = issued_at - ($1::bigint * interval '1 second'),
          admitted_at = admitted_at - ($1::bigint * interval '1 second'),
          inserted_at = inserted_at - ($1::bigint * interval '1 second'),
          retain_until = retain_until - ($1::bigint * interval '1 second')
      """,
      [elapsed]
    )
  end

  defp options(prefix, key, issued) do
    {:ok, verified} = Verified.new(key: key, issued_at: issued, verifier_id: "bound-test")

    [
      operation: {__MODULE__, :nonce},
      partition: "tenant",
      prefix: prefix,
      scope: "principal",
      key: key,
      verified: [verified],
      max_age: 300,
      retain_for: 664,
      clock_skew: 0,
      clock: Clock
    ]
  end

  defp spend(options), do: Repo.transaction(fn -> Transaction.nonce(Repo, options) end)

  defp count(prefix) do
    %{rows: [[count]]} =
      SQL.query!(Repo, ~s|SELECT count(*) FROM "#{prefix}".ash_onetime_nonce_claims|, [])

    count
  end

  defp bound(prefix) do
    %{rows: [[cutoff]]} =
      SQL.query!(Repo, ~s(SELECT cutoff FROM "#{prefix}".ash_onetime_nonce_cleanup_bound), [])

    cutoff
  end
end

defmodule AshOnetime.NonceCleanupBoundRaceTest do
  use AshOnetime.Test.StoreCase, async: false

  alias AshOnetime.{Error, Transaction, Verified, Window}

  # This store's bound moves an hour ahead, so no other test shares it.
  setup_all do
    installation = install_store!()
    {:ok, prefix: installation.schema}
  end

  @tag unboxed: true
  @tag nonce_admission_bound_lock_mutation: true
  test "an admission racing cleanup waits for its commit and refuses the swept proof", %{
    prefix: prefix
  } do
    repo = start_unboxed_repo!()
    previous = Repo.put_dynamic_repo(repo)
    parent = self()
    routines = ~s("#{Postgres.routine_schema(prefix)}")

    try do
      %{rows: [[now]]} = SQL.query!(repo, "SELECT transaction_timestamp()", [])
      # The proof's cleanup deadline lies after the committed bound and before the bound the
      # racing cleanup writes: only a fresh read after that commit refuses it.
      issued = DateTime.add(now, 1_800 - 664 - Window.cleanup_skew_margin_seconds(), :second)
      Clock.freeze(issued)
      options = options(prefix, "race-replay", issued)
      assert {:ok, :ok} = spend(options)
      age_rows(prefix, 1_860)

      cleaner =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)

          Repo.transaction(fn ->
            SQL.query!(
              repo,
              "SELECT #{routines}.ash_onetime_raise_nonce_cleanup_bound($1::timestamptz)",
              [DateTime.add(now, 3_600, :second)]
            )

            %{rows: [[deleted]]} =
              SQL.query!(repo, "SELECT #{routines}.ash_onetime_cleanup_nonce(100)", [])

            send(parent, {:cleaned, deleted})

            receive do
              :commit -> :ok
            end
          end)
        end)

      assert_receive {:cleaned, 1}, 30_000

      replay =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)
          Clock.freeze(issued)

          Repo.transaction(fn ->
            %{rows: [[backend]]} = SQL.query!(repo, "SELECT pg_backend_pid()", [])
            send(parent, {:replay_backend, backend})
            Transaction.nonce(Repo, options)
          end)
        end)

      assert_receive {:replay_backend, backend}, 30_000
      assert :waiting = await_lock_wait(repo, backend)
      send(cleaner.pid, :commit)
      assert {:ok, :ok} = Task.await(cleaner, 30_000)

      assert {:ok, {:error, %Error{code: :invalid_nonce_window}}} = Task.await(replay, 30_000)
      assert count(prefix) == 0
    after
      SQL.query!(repo, ~s(TRUNCATE "#{prefix}".ash_onetime_nonce_claims), [])
      Repo.put_dynamic_repo(previous)
    end
  end

  defp await_lock_wait(repo, backend) do
    Enum.reduce_while(1..1_000, :running, fn _attempt, state ->
      %{rows: rows} =
        SQL.query!(repo, "SELECT wait_event_type FROM pg_stat_activity WHERE pid = $1", [backend])

      if rows == [["Lock"]] do
        {:halt, :waiting}
      else
        Process.sleep(10)
        {:cont, state}
      end
    end)
  end

  defp age_rows(prefix, elapsed) do
    SQL.query!(
      Repo,
      """
      UPDATE "#{prefix}".ash_onetime_nonce_claims
      SET issued_at = issued_at - ($1::bigint * interval '1 second'),
          admitted_at = admitted_at - ($1::bigint * interval '1 second'),
          inserted_at = inserted_at - ($1::bigint * interval '1 second'),
          retain_until = retain_until - ($1::bigint * interval '1 second')
      """,
      [elapsed]
    )
  end

  defp options(prefix, key, issued) do
    {:ok, verified} = Verified.new(key: key, issued_at: issued, verifier_id: "bound-test")

    [
      operation: {__MODULE__, :nonce},
      partition: "tenant",
      prefix: prefix,
      scope: "principal",
      key: key,
      verified: [verified],
      max_age: 300,
      retain_for: 664,
      clock_skew: 0,
      clock: Clock
    ]
  end

  defp spend(options), do: Repo.transaction(fn -> Transaction.nonce(Repo, options) end)

  defp count(prefix) do
    %{rows: [[count]]} =
      SQL.query!(Repo, ~s|SELECT count(*) FROM "#{prefix}".ash_onetime_nonce_claims|, [])

    count
  end
end
