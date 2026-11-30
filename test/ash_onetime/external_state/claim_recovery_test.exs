defmodule AshOnetime.Test.ClaimRecovery do
  @moduledoc false

  alias AshOnetime.Test.{ExternalPeer, Repo}
  alias Ecto.Adapters.SQL

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Policy do
    @moduledoc false
    use Ash.Policy.SimpleCheck

    @impl true
    def describe(_opts), do: "the caller may recover effects"

    @impl true
    def match?(actor, _context, _opts), do: match?(%{allowed?: true}, actor)
  end

  defmodule Run do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, _opts, context) do
      with {:ok, key} <- AshOnetime.ExternalEffect.operation_key(input),
           {:ok, value} <- AshOnetime.ExternalEffect.result(input) do
        AshOnetime.Test.ClaimRecovery.finish(input.resource, key, value, context)
      end
    end
  end

  defmodule Local do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, _opts, _context) do
      id = Ash.ActionInput.get_argument(input, :operation_key)
      value = Ash.ActionInput.get_argument(input, :value)
      AshOnetime.Test.ClaimRecovery.append(input.resource, id, value)
    end
  end

  def version, do: Process.get({__MODULE__, :version}, 1)

  def capture(_subject, %{actor: %{owner: owner}}) do
    value = Process.get({__MODULE__, :capture}, %{"owner" => owner})
    {:ok, value}
  end

  def authorize(%{"owner" => owner}, %{actor: %{owner: owner}}), do: :ok
  def authorize(_value, _context), do: :forbidden

  def execute(id, subject, _context) do
    pause(:before_execute, id)
    value = ExternalPeer.execute(schema(subject.resource), id, 42)
    pause(:after_execute, id)
    {:ok, value}
  end

  def recover(id, input, _context) do
    if observer = Process.get({__MODULE__, :observe}) do
      send(observer, {:recovery_input, input})
    end

    disposition = if mode() == :unknown, do: :unknown, else: :authoritative
    result = ExternalPeer.recover(schema(input.resource), id, disposition)
    pause(:after_recover, id)
    result
  end

  def finalize(value, input, context) do
    {:ok, persisted} = finish(input.resource, input.claim_id, value, context)

    case mode() do
      :hold -> :hold
      :raise -> raise "failed after local write"
      :encode -> {:ok, :invalid_integer}
      {:reenter, key} -> action(input.resource, key, context.actor, context.tenant)
      _other -> {:ok, persisted}
    end
  end

  def finish(resource, id, value, context) do
    resource
    |> Ash.ActionInput.for_action(:finish, %{operation_key: id, value: value},
      actor: context.actor,
      tenant: context.tenant,
      authorize?: true
    )
    |> Ash.run_action(authorize?: true)
  end

  def append(resource, id, value) do
    ExternalPeer.append_local!(schema(resource), id, value)
    pause(:after_finalize, id)
    {:ok, value}
  end

  def resolve(subject, _context), do: {:ok, subject.to_tenant}

  def action(resource, key, actor, tenant) do
    resource
    |> Ash.ActionInput.for_action(:perform, %{request_key: key},
      actor: actor,
      tenant: tenant,
      authorize?: true
    )
    |> Ash.run_action(authorize?: true)
  end

  def mode(value), do: Process.put({__MODULE__, :mode}, value)
  defp mode, do: Process.get({__MODULE__, :mode})

  defp pause(stage, id) do
    case mode() do
      {^stage, observer, reference} ->
        %{rows: [[pid, isolation, role]]} =
          SQL.query!(
            Repo.get_dynamic_repo(),
            "SELECT pg_backend_pid(), current_setting('transaction_isolation'), current_user",
            []
          )

        send(observer, {:recovery_pause, reference, id, pid, isolation, role})
        receive do: ({:continue_recovery, ^reference} -> :ok)

      _other ->
        :ok
    end
  end

  defp schema(resource), do: AshPostgres.DataLayer.Info.schema(resource)

  def source(resource, schema, revision, recovery?) do
    recovery =
      if recovery? do
        """
        recovery do
          action :reconcile
          context #{inspect(__MODULE__)}
          pending :open_claims
        end
        """
      else
        ""
      end

    recovery_actions =
      if recovery == "" do
        ""
      else
        """
        action :reconcile, :struct do
          constraints instance_of: AshOnetime.Recovery.Result
          transaction? true
          argument :claim_id, :uuid, allow_nil?: false
          run {AshOnetime.Recovery.Run, protection: :perform}
        end

        action :open_claims, :struct do
          constraints instance_of: AshOnetime.Recovery.Page
          transaction? true
          argument :limit, :integer, allow_nil?: false, constraints: [min: 1, max: 100]
          argument :after, :string, constraints: [max_length: 100]
          run {AshOnetime.Recovery.Pending, protection: :perform}
        end
        """
      end

    """
    defmodule #{inspect(resource)} do
      use Ash.Resource,
        domain: #{inspect(Domain)},
        data_layer: AshPostgres.DataLayer,
        extensions: [AshOnetime.Resource],
        authorizers: [Ash.Policy.Authorizer]

      postgres do
        table "claim_recovery_examples"
        schema #{inspect(schema)}
        repo AshOnetime.Test.Repo
      end

      attributes do
        uuid_primary_key :id
        attribute :tenant_id, :string, allow_nil?: false
      end

      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end

      policies do
        policy action([:perform, :finish]) do
          authorize_if always()
        end

        policy action([:reconcile, :open_claims]) do
          authorize_if #{inspect(Policy)}
        end
      end

      actions do
        read :lookup

        action :perform, :integer do
          transaction? true
          argument :request_key, :string, allow_nil?: false
          run #{inspect(Run)}
        end

        action :finish, :integer do
          transaction? true
          argument :operation_key, :uuid, allow_nil?: false
          argument :value, :integer, allow_nil?: false
          run #{inspect(Local)}
        end

        #{recovery_actions}
      end

      onetime do
        protect :perform do
          strategy :idempotency
          scope [{:tenant, #{inspect(__MODULE__)}}]
          key {:client, :request_key}
          fingerprint arguments: [:request_key], attributes: []

          response AshOnetime.Test.Support.ResponseCodec,
            classify: AshOnetime.Test.Support.ResponseClassifier,
            codec_opts: [revision: #{revision}]

          retention 3600
          external_effect #{inspect(__MODULE__)}
          external_lock_timeout_ms 700

          #{recovery}
        end
      end
    end
    """
  end
end

defmodule AshOnetime.ExternalState.ClaimRecoveryDeclarationTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Test.ClaimRecovery

  for {from, to, message} <- [
        {"action :reconcile\n", "action :missing\n", ~r/recovery action.*does not exist/},
        {"action :reconcile\n", "action :lookup\n", ~r/recovery action.*generic/},
        {"transaction? true\n  argument :claim_id", "transaction? false\n  argument :claim_id",
         ~r/recovery action.*transaction/},
        {"argument :claim_id, :uuid", "argument :claim_id, :string", ~r/claim_id.*uuid/},
        {"instance_of: AshOnetime.Recovery.Result", "instance_of: Date", ~r/Recovery.Result/},
        {"external_effect AshOnetime.Test.ClaimRecovery", "", ~r/requires external_effect/}
      ] do
    test "recovery declaration refuses #{inspect(from)} changed to #{inspect(to)}" do
      resource = Module.concat(__MODULE__, Fixture)

      on_exit(fn ->
        :code.purge(resource)
        :code.delete(resource)
      end)

      source = ClaimRecovery.source(resource, "public", 1, true)
      modified = String.replace(source, unquote(from), unquote(to))
      refute modified == source
      assert_raise Spark.Error.DslError, unquote(Macro.escape(message)), fn ->
        Code.compile_string(modified)
      end
    end
  end
end

for partitions <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.ClaimRecoveryTest,
              "Claims#{partitions || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false

    alias AshOnetime.Error
    alias AshOnetime.Test.{ClaimRecovery, ExternalPeer, StoreCase}

    @moduletag hash_partitions: partitions
    @compile {:no_warn_undefined, [AshOnetime, AshOnetime.Recovery]}

    setup_all c do
      resource = Module.concat(__MODULE__, Resource)
      compile_resource(resource, c.schema)

      on_exit(fn ->
        :code.purge(resource)
        :code.delete(resource)
      end)

      {:ok, resource: resource}
    end

    setup c do
      ExternalPeer.install!(c.schema)

      SQL.query!(
        Repo,
        "GRANT INSERT, SELECT ON #{rel(c, "external_local_effects")} TO #{q(c.runtime)}",
        []
      )

      SQL.query!(
        Repo,
        "GRANT USAGE ON ALL SEQUENCES IN SCHEMA #{q(c.schema)} TO #{q(c.runtime)}",
        []
      )

      {:ok, runtime_repo: connection!(c, :runtime, 4)}
    end

    test "generic Ash recovery joins the caller transaction and uses its dynamic repo", c do
      id = abandon(c, "same-transaction", :after_execute)
      parent = self()
      reference = make_ref()

      {caller, monitor} =
        StoreCase.start_monitored_worker(fn ->
          ClaimRecovery.mode({:after_recover, parent, reference})
          Process.put({ClaimRecovery, :observe}, parent)

          result =
            runtime_transaction(c, fn ->
              recover(c, id)
            end)

          send(parent, {:done, self(), result})
        end)

      assert_receive {:recovery_input,
                      %{
                        claim_id: ^id,
                        attempt: 2,
                        admitted_at: %DateTime{},
                        binding: %{"owner" => "owner"},
                        resource: resource,
                        action: :perform,
                        subject: nil
                      }},
                     5000

      assert resource == c.resource
      assert_receive {:recovery_pause, ^reference, ^id, _, "read committed", role}, 5000
      assert role == c.runtime
      assert attempt(c, id) == 2
      send(caller, {:continue_recovery, reference})
      assert_receive {:done, ^caller, {:ok, {:ok, %{state: :finalized, response: 42}}}}, 5000
      assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 5000
      assert {:ok, %{state: :finalized}} = state(c, id)
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
    end

    test "policy, ownership, tenant and foreign row locks cannot reveal or grant a claim", c do
      id = abandon(c, "foreign", :before_execute)

      assert {:error, %Ash.Error.Forbidden{}} = recover(c, id, actor: actor("owner", false))
      assert_error(recover(c, id, actor: actor("other")), :claim_not_found)
      assert_error(recover(c, id, tenant: "tenant-b"), :claim_not_found)
      assert_error(state(c, id, tenant: "tenant-b"), :claim_not_found)
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []

      parent = self()
      reference = make_ref()

      {locker, monitor} =
        StoreCase.start_monitored_worker(fn ->
          runtime_transaction(c, fn ->
            SQL.query!(
              c.runtime_repo,
              "SELECT id FROM #{claims(c)} WHERE id=$1 FOR NO KEY UPDATE",
              [Ecto.UUID.dump!(id)]
            )

            send(parent, {:locked, reference})
            receive do: ({:release, ^reference} -> :ok)
          end)
        end)

      assert_receive {:locked, ^reference}, 5000
      now = System.monotonic_time(:millisecond)
      missing = error_leaf(recover(c, Ecto.UUID.generate(), actor: actor("other")))
      locked = error_leaf(recover(c, id, actor: actor("other")))
      assert System.monotonic_time(:millisecond) - now < 600
      assert locked == missing
      assert locked.code == :claim_not_found
      assert attempt(c, id) == 1
      send(locker, {:release, reference})
      assert_receive {:DOWN, ^monitor, :process, ^locker, :normal}, 5000
    end

    test "foreign Repo module is refused before authorize or a claim read", c do
      id = abandon(c, "foreign-repo", :before_execute)
      previous = Repo.get_dynamic_repo()

      assert_error(recover(c, id, repo: AshOnetime.Test.ClaimRecovery.ForeignRepo), :invalid_request)
      assert Repo.get_dynamic_repo() == previous
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    test "NULL ownership is invisible by id but the original key can recover without backfill", c do
      id = abandon(c, "legacy", :after_execute)

      {:ok, _} =
        owner_replica(c, fn ->
          SQL.query!(
            c.owner_repo,
            """
            UPDATE #{claims(c)}
            SET recovery_context=NULL, recovery_tenant=NULL, recovery_codec=NULL,
                recovery_response_digest=NULL, recovery_binding_digest=NULL
            WHERE id=$1
            """,
            [Ecto.UUID.dump!(id)]
          )
        end)

      assert_error(recover(c, id), :claim_not_found)
      assert_error(state(c, id), :claim_not_found)
      assert {:ok, %{ids: []}} = pending(c)
      assert attempt(c, id) == 1
      Process.put({ClaimRecovery, :observe}, self())
      assert {:ok, 42} = original(c, "legacy")
      assert_receive {:recovery_input, %{claim_id: ^id, binding: nil, subject: %Ash.ActionInput{}}}
      assert [[nil, nil, nil, nil, nil]] = binding_columns(c, id)
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
    end

    test "pending uses SQL tenant scope, skips refused rows and advances the bounded cursor", c do
      refused = abandon(c, "refused", :before_execute, actor("other"))
      _other_tenant = abandon(c, "other-tenant", :before_execute, actor(), "tenant-b")
      owned = abandon(c, "owned", :before_execute)

      assert {:ok, %{ids: [], next: cursor}} = pending(c, limit: 1)
      assert is_binary(cursor)
      assert {:ok, %{ids: [^owned], next: nil}} = pending(c, limit: 1, after: cursor)
      assert attempt(c, refused) == 1
      assert attempt(c, owned) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    test "context capture refuses new atoms and unsupported persisted versions precede the grant", c do
      atom = String.to_atom("claim_recovery_#{System.unique_integer([:positive])}")
      Process.put({ClaimRecovery, :capture}, %{"bad" => [atom]})
      assert_error(original(c, "bad-context"), :recovery_context_invalid)
      assert scalar(c.runtime_repo, "SELECT count(*) FROM #{claims(c)}") == 0
      Process.delete({ClaimRecovery, :capture})

      id = abandon(c, "old-context", :before_execute)
      Process.put({ClaimRecovery, :version}, 2)
      assert_error(recover(c, id), :claim_not_found)
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    test "claim binding cannot change after admission", c do
      id = abandon(c, "immutable", :before_execute)
      assert [[context, tenant, tag, response, digest]] = binding_columns(c, id)
      assert is_binary(context) and is_binary(tenant) and is_binary(tag)
      assert byte_size(response) == 32 and byte_size(digest) == 32

      columns =
        ~w(recovery_context recovery_tenant recovery_codec recovery_response_digest recovery_binding_digest)

      for column <- columns do
        assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
                 SQL.query(
                   c.runtime_repo,
                   "UPDATE #{claims(c)} SET #{column}=NULL WHERE id=$1",
                   [Ecto.UUID.dump!(id)]
                 )
      end
    end

    test "absence is a new verdict on each recovery and never dispatches execute", c do
      id = abandon(c, "absent", :before_execute)
      assert {:ok, %{state: :unresolved, attempt: 1}} = state(c, id)
      assert {:ok, %{state: :absent_proven, attempt: 2}} = recover(c, id)
      assert {:ok, %{state: :absent_proven, attempt: 2}} = state(c, id)
      assert {:ok, %{state: :absent_proven, attempt: 3}} = recover(c, id)
      assert outcomes(c, id) == [[2, "absent_proven"], [3, "absent_proven"]]
      assert ExternalPeer.calls(c.schema) == [["recover", id], ["recover", id]]
    end

    test "unknown records held through the same PID repo and restores the caller selection", c do
      id = abandon(c, "unknown", :before_execute)
      previous = Repo.get_dynamic_repo()
      ClaimRecovery.mode(:unknown)

      assert_error(recover(c, id), :outcome_unknown)
      assert Repo.get_dynamic_repo() == previous
      assert {:ok, %{state: :held, attempt: 2}} = state(c, id)
      assert outcomes(c, id) == [[2, "held"]]
      assert ExternalPeer.calls(c.schema) == [["recover", id]]
    end

    for {mode, code} <- [
          {:hold, :outcome_unknown},
          {:raise, :outcome_unknown},
          {:encode, :response_value_invalid},
          {{:reenter, "finalize"}, :request_in_progress}
        ] do
      test "finalize #{inspect(mode)} rolls back local writes and holds the attempt", c do
        id = abandon(c, "finalize", :after_execute)
        ClaimRecovery.mode(unquote(Macro.escape(mode)))
        assert_error(recover(c, id), unquote(code))
        assert outcomes(c, id) == [[2, "held"]]
        assert ExternalPeer.count(c.schema, "external_local_effects") == 0
        assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
      end
    end

    for stage <- [:after_recover, :after_finalize] do
      test "backend death at #{stage} leaves the ledger unresolved", c do
        id = abandon(c, "backend-death", :after_execute)
        {caller, monitor, reference} = paused_recovery(c, id, unquote(stage))
        assert_receive {:recovery_pause, ^reference, ^id, backend, _, _}, 5000
        assert {:ok, %{state: :unresolved}} = state(c, id)
        assert scalar(Repo, "SELECT pg_terminate_backend($1)", [backend])
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 5000
        assert {:ok, %{state: :unresolved}} = state(c, id)
        assert ExternalPeer.count(c.schema, "external_local_effects") == 0
      end
    end

    test "a second same-key worker cannot dispatch while recovery owns the attempt", c do
      id = abandon(c, "race", :after_execute)
      {caller, monitor, reference} = paused_recovery(c, id, :after_recover)
      assert_receive {:recovery_pause, ^reference, ^id, _, _, _}, 5000
      assert_error(original(c, "race"), :request_in_progress)
      assert attempt(c, id) == 2
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
      record_current_outcome(c, id, "held")
      send(caller, {:continue_recovery, reference})
      assert_receive {:done, ^caller, {:ok, %{state: :finalized, response: 42}}}, 5000
      assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 5000
      assert outcomes(c, id) == [[2, "held"]]
      assert {:ok, %{state: :finalized, attempt: 2}} = state(c, id)
      assert {:ok, %{state: :finalized, attempt: 2, response: 42}} = recover(c, id)
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
    end

    test "an expired response is never decoded or reopened", c do
      assert {:ok, 42} = original(c, "expired")
      assert [["execute", id]] = ExternalPeer.calls(c.schema)

      age_claim(c, id, retain: "transaction_timestamp()+interval '1 day'")
      assert_error(recover(c, id), :response_expired)
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == [["execute", id]]
    end

    test "changed response declaration rolls back finalization and holds the attempt", c do
      id = abandon(c, "contract", :after_execute)
      compile_resource(c.resource, c.schema, 2)

      try do
        assert_error(recover(c, id), :response_contract_mismatch)
        assert outcomes(c, id) == [[2, "held"]]
        assert ExternalPeer.count(c.schema, "external_local_effects") == 0
      after
        compile_resource(c.resource, c.schema)
      end
    end

    defp compile_resource(resource, schema, revision \\ 1) do
      if Code.ensure_loaded?(resource) do
        :code.purge(resource)
        :code.delete(resource)
      end

      [{^resource, _binary}] =
        resource
        |> ClaimRecovery.source(schema, revision, Code.ensure_loaded?(AshOnetime.Recovery.Run))
        |> Code.compile_string()
    end

    defp actor(owner \\ "owner", allowed? \\ true), do: %{owner: owner, allowed?: allowed?}

    defp abandon(c, key, stage, actor \\ actor(), tenant \\ "tenant-a") do
      parent = self()
      reference = make_ref()

      {caller, monitor} =
        StoreCase.start_monitored_worker(fn ->
          ClaimRecovery.mode({stage, parent, reference})
          original(c, key, actor, tenant)
        end)

      assert_receive {:recovery_pause, ^reference, id, _, _, _}, 5000
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 5000
      id
    end

    defp paused_recovery(c, id, stage) do
      parent = self()
      reference = make_ref()

      {caller, monitor} =
        StoreCase.start_monitored_worker(fn ->
          ClaimRecovery.mode({stage, parent, reference})
          send(parent, {:done, self(), recover(c, id)})
        end)

      {caller, monitor, reference}
    end

    defp original(c, key, actor \\ actor(), tenant \\ "tenant-a") do
      previous = Repo.put_dynamic_repo(c.runtime_repo)

      try do
        ClaimRecovery.action(c.resource, key, actor, tenant)
      after
        Repo.put_dynamic_repo(previous)
      end
    end

    defp options(c, opts) do
      {repo, opts} = Keyword.pop(opts, :repo, c.runtime_repo)
      [actor: actor(), tenant: "tenant-a", context: %{data_layer: %{repo: repo}}]
      |> Keyword.merge(opts)
    end

    defp recover(c, id, opts \\ []),
      do: AshOnetime.recover_claim(c.resource, :perform, id, options(c, opts))

    defp state(c, id, opts \\ []),
      do: AshOnetime.Recovery.state(c.resource, :perform, id, options(c, opts))

    defp pending(c, opts \\ []),
      do: AshOnetime.Recovery.pending(c.resource, :perform, options(c, opts))

    defp attempt(c, id) do
      scalar(c.runtime_repo, "SELECT effect_attempt FROM #{claims(c)} WHERE id=$1", [
        Ecto.UUID.dump!(id)
      ])
    end

    defp outcomes(c, id) do
      SQL.query!(
        c.runtime_repo,
        "SELECT attempt,outcome FROM #{rel(c, "ash_onetime_effect_outcomes")} WHERE claim_id=$1 ORDER BY attempt",
        [Ecto.UUID.dump!(id)]
      ).rows
    end

    defp record_current_outcome(c, id, outcome) do
      keys = if c[:hash_partitions], do: "operation_hash,logical_partition,", else: ""

      assert %{num_rows: 1} =
               SQL.query!(
                 c.runtime_repo,
                 """
                 INSERT INTO #{rel(c, "ash_onetime_effect_outcomes")}
                   (#{keys}claim_id,attempt,outcome,recorded_at)
                 SELECT #{keys}id,effect_attempt,$2,transaction_timestamp() FROM #{claims(c)}
                 WHERE id=$1
                 """,
                 [Ecto.UUID.dump!(id), outcome]
               )
    end

    defp binding_columns(c, id) do
      SQL.query!(
        c.runtime_repo,
        """
        SELECT recovery_context,recovery_tenant,recovery_codec,recovery_response_digest,recovery_binding_digest
        FROM #{claims(c)} WHERE id=$1
        """,
        [Ecto.UUID.dump!(id)]
      ).rows
    end

    defp claims(c), do: rel(c, "ash_onetime_idempotency_claims")

    defp assert_error({:error, error}, code), do: assert(Error.code(error) == code)
    defp error_leaf({:error, %Error{} = error}), do: error

    defp error_leaf({:error, %{errors: errors}}),
      do: Enum.find(errors, &match?(%Error{}, &1)) |> Map.take([:code, :message, :details])
  end
end
