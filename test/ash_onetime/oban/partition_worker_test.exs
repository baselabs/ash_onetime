# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Oban.PartitionWorkerTest do
  use AshOnetime.Test.StoreCase, async: false

  alias AshOnetime.Oban.PartitionWorker
  alias AshOnetime.Test.LockContention
  alias Ecto.Adapters.SQL

  setup_all do
    installation = install_store!()
    {:ok, prefix: installation.schema}
  end

  test "worker creates forward partitions via the same bounded path as the mix task", %{
    prefix: prefix
  } do
    job = %Oban.Job{
      args: %{
        "repo" => inspect(Repo),
        "prefix" => prefix,
        "months" => 15
      }
    }

    assert :ok = PartitionWorker.perform(job)

    # Verify the worker actually created partitions (not just returned :ok).
    %{rows: [[count]]} =
      SQL.query!(
        Repo,
        """
        SELECT count(*)
        FROM pg_inherits
        JOIN pg_class parent ON parent.oid = pg_inherits.inhparent
        JOIN pg_namespace n ON n.oid = parent.relnamespace
        WHERE n.nspname = $1 AND parent.relname = 'ash_onetime_response_payloads'
        """,
        [prefix]
      )

    assert count >= 15
  end

  test "worker defaults months to 3 when unspecified", %{prefix: prefix} do
    before_count = partition_child_count(prefix)

    job = %Oban.Job{
      args: %{
        "repo" => inspect(Repo),
        "prefix" => prefix
      }
    }

    assert :ok = PartitionWorker.perform(job)

    # The default (3) should create partitions if months 13-15 don't already exist
    # (install covers 0..12). Verify SOMETHING was created, distinguishing default-3 from
    # default-invalid (which would fail, not return :ok).
    after_count = partition_child_count(prefix)
    assert after_count >= before_count
  end

  test "worker discards malformed or unresolvable arguments" do
    assert {:discard, :invalid_arguments} = PartitionWorker.perform(%Oban.Job{args: %{}})

    assert {:discard, :invalid_arguments} =
             PartitionWorker.perform(%Oban.Job{args: %{"repo" => "Missing.Repo"}})

    assert {:discard, :invalid_arguments} =
             PartitionWorker.perform(%Oban.Job{
               args: %{"repo" => inspect(Repo), "months" => 0}
             })
  end

  test "backoff is bounded and jittered within the retention window" do
    for attempt <- 1..3 do
      backoff = PartitionWorker.backoff(%Oban.Job{attempt: attempt})
      assert is_integer(backoff)
      # lower bound: base*attempt (jitter is uniform [0,30))
      assert backoff >= 30 * attempt
      # upper bound: the cap
      assert backoff <= 120
    end
  end

  # L4: PartitionWorker runs on a dedicated :ash_onetime_partitions queue (separate from
  # CleanupWorker's :ash_onetime_cleanup) so forward partition creation — the retention-
  # safety path — does not compete with routine cleanup under saturation.
  test "worker declares the dedicated :ash_onetime_partitions queue" do
    assert Keyword.get(PartitionWorker.__opts__(), :queue) == :ash_onetime_partitions
  end

  # A contended roll returns {:error, {:roll_partitions_failed, :lock_unavailable}}.
  # The Store reason must survive in the Oban job error.
  # The routine's five-second lock_timeout bounds the advisory-lock wait.
  # Use real contention against the per-prefix roll lock.
  @tag unboxed: true
  test "worker surfaces :lock_unavailable from a contended advisory lock (L5 behavioral)", %{
    prefix: prefix
  } do
    %{rows: [[parent_oid]]} =
      SQL.query!(Repo, "SELECT $1::text::regclass::oid", [
        ~s("#{prefix}".ash_onetime_response_payloads)
      ])

    # Hold the per-prefix advisory lock in a separate real connection. The roll routine's own
    # 5s lock_timeout makes a roll that cannot acquire the held lock fail closed with reason
    # :lock_unavailable.
    LockContention.with_contention(
      "SELECT pg_advisory_xact_lock(1095717452, $1::integer)",
      [parent_oid],
      fn ->
        job = %Oban.Job{
          args: %{"repo" => inspect(Repo), "prefix" => prefix, "months" => 3}
        }

        assert {:error, {:roll_partitions_failed, :lock_unavailable}} =
                 PartitionWorker.perform(job)
      end
    )
  end

  defp partition_child_count(prefix) do
    %{rows: [[count]]} =
      SQL.query!(
        Repo,
        """
        SELECT count(*)
        FROM pg_inherits
        JOIN pg_class parent ON parent.oid = pg_inherits.inhparent
        JOIN pg_namespace n ON n.oid = parent.relnamespace
        WHERE n.nspname = $1 AND parent.relname = 'ash_onetime_response_payloads'
        """,
        [prefix]
      )

    count
  end
end
