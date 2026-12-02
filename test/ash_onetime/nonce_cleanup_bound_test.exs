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
    # The acceptance clock trails the database clock: the proof is still inside max_age and
    # its acceptance deadline is the database time. The bound starts at install time, before
    # that deadline. Aging the row stands for a database clock that ran further ahead.
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])
    issued = DateTime.add(now, -deadline_offset(), :second)
    Clock.freeze(issued)
    options = options(prefix, "swept-replay", issued)
    assert {:ok, :ok} = spend(options)
    age_rows(prefix, 366)

    assert {:ok, %{nonce: 1}} = Store.cleanup(target, 100)
    assert count(prefix) == 0

    assert {:ok, {:error, %Error{code: :invalid_nonce_window}}} = spend(options)
    assert count(prefix) == 0
  end

  @tag nonce_swept_max_age_mutation: true
  test "a swept proof stays refused when the retry presents a longer retention", %{
    prefix: prefix,
    target: target
  } do
    %{rows: [[now]]} = SQL.query!(Repo, "SELECT transaction_timestamp()", [])
    issued = DateTime.add(now, -deadline_offset(), :second)
    Clock.freeze(issued)
    short = options(prefix, "swept-retention", issued) |> Keyword.put(:retain_for, 300)
    assert {:ok, :ok} = spend(short)
    age_rows(prefix, 2)

    assert {:ok, %{nonce: 1}} = Store.cleanup(target, 100)
    longer = Keyword.put(short, :retain_for, 664)
    assert {:ok, {:error, %Error{code: :invalid_nonce_window}}} = spend(longer)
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

  # Seconds from issuance to the acceptance deadline admission compares for `options/3`.
  defp deadline_offset, do: 300 + Window.cleanup_skew_margin_seconds()

  # Claims change only through a trusted restore session; the nonce guard refuses updates.
  defp age_rows(prefix, elapsed) do
    restore_fixture!(
      Repo.get_dynamic_repo(),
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
      issued = DateTime.add(now, 1_800 - 300 - Window.cleanup_skew_margin_seconds(), :second)
      Clock.freeze(issued)
      options = options(prefix, "race-replay", issued)
      assert {:ok, :ok} = spend(options)
      age_rows(prefix, 2_200)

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

  @tag unboxed: true
  @tag cleanup_nonce_first_mutation: true
  test "compound cleanup takes the bound key before it locks a claim row", %{prefix: prefix} do
    repo = start_unboxed_repo!()
    previous = Repo.put_dynamic_repo(repo)
    parent = self()
    bound = ~s("#{prefix}".ash_onetime_nonce_cleanup_bound)

    try do
      claim = insert_expired_claim!(repo, prefix)

      holder =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)

          Repo.transaction(fn ->
            SQL.query!(
              repo,
              "SELECT pg_advisory_xact_lock_shared(1095716418, b.tableoid::integer) FROM #{bound} b",
              []
            )

            send(parent, :holding)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :holding, 30_000

      cleaner =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)
          Store.cleanup(Postgres.for_repo(Repo, prefix), 100)
        end)

      assert :waiting = await_bound_wait(repo)

      # The waiting cleanup holds no claim row, so an admission holding the key never
      # waits on one.
      assert {:ok, %{num_rows: 1}} =
               SQL.query(
                 repo,
                 ~s(SELECT id FROM "#{prefix}".ash_onetime_idempotency_claims WHERE id=$1::uuid FOR UPDATE NOWAIT),
                 [Ecto.UUID.dump!(claim)]
               )

      send(holder.pid, :release)
      assert {:ok, :ok} = Task.await(holder, 30_000)
      assert {:ok, %{idempotency: 1}} = Task.await(cleaner, 30_000)
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  defp await_bound_wait(repo) do
    Enum.reduce_while(1..1_000, :running, fn _attempt, state ->
      %{rows: [[waiting]]} =
        SQL.query!(
          repo,
          "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND classid=1095716418::oid AND NOT granted",
          []
        )

      if waiting > 0 do
        {:halt, :waiting}
      else
        Process.sleep(10)
        {:cont, state}
      end
    end)
  end

  defp insert_expired_claim!(repo, prefix) do
    id = Ecto.UUID.generate()
    payload = "compound-#{id}"
    partition_date = Date.utc_today()

    restore_fixture!(
      repo,
      """
      INSERT INTO "#{prefix}".ash_onetime_idempotency_claims
        (id, operation_hash, scope_hash, key_hash, fingerprint, state,
         response_partition, response_codec, response_digest,
         admitted_at, retain_until, inserted_at)
      VALUES ($1::uuid, $2, $3, $4, $5, 'complete', $6, 'test', $7,
              transaction_timestamp() - interval '2 hours',
              transaction_timestamp() - interval '1 hour',
              transaction_timestamp() - interval '2 hours')
      """,
      [
        Ecto.UUID.dump!(id),
        hash("operation:" <> id),
        hash("scope:" <> id),
        hash("key:" <> id),
        hash("fingerprint:" <> id),
        partition_date,
        :crypto.hash(:sha256, payload)
      ]
    )

    SQL.query!(
      repo,
      """
      INSERT INTO "#{prefix}".ash_onetime_response_payloads
        (partition_date, claim_id, encoded_response)
      VALUES ($1, $2::uuid, $3)
      """,
      [partition_date, Ecto.UUID.dump!(id), payload]
    )

    id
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

  # Claims change only through a trusted restore session; the nonce guard refuses updates.
  defp age_rows(prefix, elapsed) do
    restore_fixture!(
      Repo.get_dynamic_repo(),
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
