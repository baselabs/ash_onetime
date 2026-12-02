# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Cache.EtsTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Cache.Entry
  alias AshOnetime.Cache.Ets

  # The ETS adapter owns a named table under AshOnetime.Cache.Ets; start the owning GenServer
  # per test and clear between cases. async: false because the named table is VM-global.
  setup do
    start_supervised!({Ets, max_entries: 3})
    Ets.clear()
    :ok
  end

  test "rejects a zero cap and misspelled options before starting the process" do
    assert {:error, %Spark.Options.ValidationError{key: :max_entries}} =
             Ets.start_link(max_entries: 0)

    assert {:error, %Spark.Options.ValidationError{}} = Ets.start_link(max_entires: 1)
  end

  describe "get/put/delete" do
    test "a stored entry is returned by get and removed by delete" do
      entry = %Entry{claim_id: Ecto.UUID.generate(), payload: "payload-1"}
      assert :ok = Ets.put("key-1", entry, 60)

      assert {:ok, ^entry} = Ets.get("key-1")

      assert :ok = Ets.delete("key-1")
      assert :miss = Ets.get("key-1")
    end

    test "a miss returns :miss without error" do
      assert :miss = Ets.get("absent")
    end

    test "put rejects a non-positive ttl" do
      entry = %Entry{claim_id: Ecto.UUID.generate(), payload: "payload"}

      assert {:error, :invalid_entry} = Ets.put("key", entry, 0)
      assert {:error, :invalid_entry} = Ets.put("key", entry, -1)
    end
  end

  describe "TTL expiry" do
    test "an entry past its TTL is rejected and lazily deleted" do
      entry = %Entry{claim_id: Ecto.UUID.generate(), payload: "expiring"}
      assert :ok = Ets.put("ttl-fresh-key", entry, 60)

      # Fresh: put computed a future deadline, so the entry is returned whole.
      assert {:ok, ^entry} = Ets.get("ttl-fresh-key")

      expired_key = "ttl-expired-key"
      assert :ok = Ets.put(expired_key, entry, 60)
      :ets.insert(AshOnetime.Cache.Ets, {expired_key, entry, System.monotonic_time(:second) - 1})

      assert :miss = Ets.get(expired_key)
      assert [] = :ets.lookup(AshOnetime.Cache.Ets, expired_key)
    end
  end

  describe "bounded eviction" do
    # max_entries is 3 (set in setup). The 4th put evicts the oldest-by-deadline entry.
    test "put evicts an entry when the cap is reached and keeps the cap bounded" do
      e1 = %Entry{claim_id: Ecto.UUID.generate(), payload: "1"}
      e2 = %Entry{claim_id: Ecto.UUID.generate(), payload: "2"}
      e3 = %Entry{claim_id: Ecto.UUID.generate(), payload: "3"}

      assert :ok = Ets.put("k1", e1, 60)
      assert :ok = Ets.put("k2", e2, 60)
      assert :ok = Ets.put("k3", e3, 60)

      e4 = %Entry{claim_id: Ecto.UUID.generate(), payload: "4"}
      assert :ok = Ets.put("k4", e4, 60)

      # Exactly one of the original three was evicted (the oldest-by-deadline; on an equal-TTL
      # tie the choice is unspecified, so the contract is "one evicted, the cap holds").
      remaining = for k <- ["k1", "k2", "k3"], match?({:ok, _}, Ets.get(k)), do: k
      assert length(remaining) == 2

      # k4 (just inserted) survives, and the cap is not exceeded.
      assert {:ok, ^e4} = Ets.get("k4")
      assert Ets.max_entries() == 3
    end

    test "eviction picks the earliest deadline, not the earliest insert" do
      # k1 has a LONGER ttl than k2, so when the cap is reached k2 (earlier deadline) is evicted.
      e1 = %Entry{claim_id: Ecto.UUID.generate(), payload: "1"}
      e2 = %Entry{claim_id: Ecto.UUID.generate(), payload: "2"}
      e3 = %Entry{claim_id: Ecto.UUID.generate(), payload: "3"}

      assert :ok = Ets.put("k1", e1, 600)
      assert :ok = Ets.put("k2", e2, 60)
      assert :ok = Ets.put("k3", e3, 600)

      e4 = %Entry{claim_id: Ecto.UUID.generate(), payload: "4"}
      assert :ok = Ets.put("k4", e4, 600)

      # k2 had the earliest deadline (60s vs 600s) so it is evicted; k1 survives.
      assert {:ok, ^e1} = Ets.get("k1")
      assert :miss = Ets.get("k2")
      assert {:ok, ^e3} = Ets.get("k3")
      assert {:ok, ^e4} = Ets.get("k4")
    end
  end

  describe "the cap under concurrent writers" do
    @tag ets_cap_serialized_mutation: true
    test "concurrent puts never leave more entries than the cap" do
      stop_supervised!(Ets)
      start_supervised!({Ets, max_entries: 1})

      1..64
      |> Task.async_stream(
        fn writer ->
          for round <- 1..50 do
            entry = %Entry{claim_id: Ecto.UUID.generate(), payload: "#{writer}-#{round}"}
            :ok = Ets.put("k#{writer}-#{round}", entry, 60)
          end
        end,
        max_concurrency: 64,
        ordered: false
      )
      |> Stream.run()

      assert entry_count() == 1
    end

    test "replacing a present key at the cap evicts nothing else" do
      e1 = %Entry{claim_id: Ecto.UUID.generate(), payload: "1"}
      e2 = %Entry{claim_id: Ecto.UUID.generate(), payload: "2"}
      e3 = %Entry{claim_id: Ecto.UUID.generate(), payload: "3"}
      replacement = %Entry{claim_id: Ecto.UUID.generate(), payload: "3b"}

      for {key, entry} <- [{"k1", e1}, {"k2", e2}, {"k3", e3}], do: :ok = Ets.put(key, entry, 60)
      assert :ok = Ets.put("k3", replacement, 60)

      assert {:ok, ^e1} = Ets.get("k1")
      assert {:ok, ^e2} = Ets.get("k2")
      assert {:ok, ^replacement} = Ets.get("k3")
    end

    test "put without the owning process is unavailable, not a crash" do
      stop_supervised!(Ets)
      entry = %Entry{claim_id: Ecto.UUID.generate(), payload: "x"}
      assert {:error, :unavailable} = Ets.put("k", entry, 60)
    end
  end

  defp entry_count, do: :ets.info(Ets, :size) - 1

  describe "clear" do
    test "clear drops every entry but retains the config" do
      e = %Entry{claim_id: Ecto.UUID.generate(), payload: "x"}
      assert :ok = Ets.put("k", e, 60)
      assert {:ok, ^e} = Ets.get("k")

      assert :ok = Ets.clear()
      assert :miss = Ets.get("k")

      # The config (max_entries) survives clear.
      assert Ets.max_entries() == 3

      # The cache is still usable after clear.
      assert :ok = Ets.put("k2", e, 60)
      assert {:ok, ^e} = Ets.get("k2")
    end
  end
end
