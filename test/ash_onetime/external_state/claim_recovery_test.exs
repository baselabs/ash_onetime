# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ClaimRecovery do
  @moduledoc false

  alias AshOnetime.Test.{ClaimRecovery, ExternalPeer, Repo}
  alias AshPostgres.DataLayer.Info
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
    def match?(actor, _context, _opts) do
      if observer = Process.get({__MODULE__, :observer}) do
        send(observer, {:recovery_policy, Repo.in_transaction?()})
      end

      match?(%{allowed?: true}, actor)
    end
  end

  defmodule Run do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, _opts, context) do
      with {:ok, key} <- AshOnetime.ExternalEffect.operation_key(input),
           {:ok, value} <- AshOnetime.ExternalEffect.result(input) do
        ClaimRecovery.finish(input.resource, key, value, context)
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
      ClaimRecovery.append(input.resource, id, value)
    end
  end

  defmodule Codec do
    @moduledoc false
    alias AshOnetime.Error
    alias AshOnetime.Test.Support.ResponseCodec

    defdelegate format_tag(), to: ResponseCodec

    # A consumer codec that refuses a value outside the protected action's contract.
    def encode(value, contract, opts) do
      if contract_value?(value, contract) do
        ResponseCodec.encode(value, contract, opts)
      else
        {:error, Error.new(:response_value_invalid, "response value is outside its contract")}
      end
    end

    def decode(tag, payload, contract, opts) do
      if observer = Process.get({__MODULE__, :decode_observer}), do: send(observer, :decoded)
      ResponseCodec.decode(tag, payload, contract, opts)
    end

    defp contract_value?(value, %{result_mode: :ok}), do: value == :ok
    defp contract_value?(nil, %{result_mode: {:typed, _, _, allow_nil?}}), do: allow_nil?

    defp contract_value?(value, %{result_mode: {:typed, type, constraints, _allow_nil?}}) do
      with {:ok, cast} <- Ash.Type.cast_input(type, value, constraints),
           {:ok, constrained} <- Ash.Type.apply_constraints(type, cast, constraints) do
        Ash.Type.equal?(type, constrained, value)
      else
        _other -> false
      end
    end

    # The package normalizes a resource response against its field specs before encode.
    defp contract_value?(_value, %{kind: :resource}), do: true
  end

  defmodule ForeignRepo do
    @moduledoc false
    use AshPostgres.Repo, otp_app: :ash_onetime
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
    prefix = get_in(subject.context, [:data_layer, :schema]) || schema(subject.resource)
    value = ExternalPeer.execute(prefix, id, 42)
    pause(:after_execute, id)
    if mode() == :ambiguous_execute, do: {:error, :outcome_unknown}, else: {:ok, value}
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

  def action(resource, key, actor, tenant, context \\ %{}) do
    resource
    |> Ash.ActionInput.for_action(:perform, %{request_key: key},
      actor: actor,
      tenant: tenant,
      context: context,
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

  defp schema(resource), do: Info.schema(resource)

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

          response #{inspect(Codec)},
            classify: AshOnetime.Test.Support.ResponseClassifier,
            codec_opts: [revision: #{revision}]

          retention 3600
          external_effect #{inspect(__MODULE__)}
          external_lock_timeout_ms 1500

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

  @protected_reads """
    onetime do
      protect :reconcile do
        strategy :idempotency
        scope [{:tenant, AshOnetime.Test.ClaimRecovery}]
        key {:client, :claim_id}
        fingerprint arguments: [:claim_id], attributes: []
        response AshOnetime.Test.ClaimRecovery.Codec,
          classify: AshOnetime.Test.Support.ResponseClassifier
        retention 3600
      end
  """

  @protected_pending String.replace(@protected_reads, ":reconcile", ":open_claims")
                     |> String.replace(":claim_id", ":after")

  for {tag, name, from, to, message} <- [
        {:recovery_action_exists, :recovery_action_exists, "action :reconcile\n",
         "action :missing\n", ~r/recovery action.*does not exist/},
        {:recovery_action_exists, :pending_missing, "pending :open_claims", "pending :missing",
         ~r/recovery action.*does not exist/},
        {:recovery_action_generic, :recovery_action_generic, "action :reconcile\n",
         "action :lookup\n", ~r/recovery action.*generic/},
        {:recovery_action_generic, :pending_not_generic, "pending :open_claims",
         "pending :lookup", ~r/recovery action.*generic/},
        {:recovery_action_transaction, :recovery_action_transaction,
         "transaction? true\n  argument :claim_id", "transaction? false\n  argument :claim_id",
         ~r/recovery action.*transaction/},
        {:recovery_action_transaction, :pending_without_transaction,
         "transaction? true\n  argument :limit", "transaction? false\n  argument :limit",
         ~r/recovery action.*transaction/},
        {:recovery_action_arguments, :recovery_action_arguments, "argument :claim_id, :uuid",
         "argument :claim_id, :string", ~r/claim_id.*uuid/},
        {:recovery_action_arguments, :nullable_claim_id,
         "argument :claim_id, :uuid, allow_nil?: false", "argument :claim_id, :uuid",
         ~r/claim_id.*uuid/},
        {:recovery_action_arguments, :unbounded_pending_limit,
         "argument :limit, :integer, allow_nil?: false, constraints: [min: 1, max: 100]",
         "argument :limit, :integer, allow_nil?: false", ~r/pending action requires limit/},
        {:recovery_action_arguments, :pending_wrong_limit,
         "argument :limit, :integer, allow_nil?: false, constraints: [min: 1, max: 100]",
         "argument :limit, :string, allow_nil?: false", ~r/pending action requires limit/},
        {:recovery_action_arguments, :pending_wrong_cursor,
         "argument :after, :string, constraints: [max_length: 100]", "argument :after, :integer",
         ~r/pending action requires limit.*after/},
        {:recovery_action_result, :recovery_action_result,
         "instance_of: AshOnetime.Recovery.Result", "instance_of: Date", ~r/Recovery.Result/},
        {:recovery_action_result, :pending_wrong_return, "instance_of: AshOnetime.Recovery.Page",
         "instance_of: Date", ~r/Recovery.Page/},
        {:recovery_action_run, :recovery_action_run,
         "run {AshOnetime.Recovery.Run, protection: :perform}",
         "run AshOnetime.Test.ClaimRecovery.Local", ~r/must use AshOnetime.Recovery.Run/},
        {:recovery_action_run, :pending_wrong_run,
         "run {AshOnetime.Recovery.Pending, protection: :perform}",
         "run AshOnetime.Test.ClaimRecovery.Local", ~r/must use AshOnetime.Recovery.Pending/},
        {:recovery_action_run, :recovery_run_wrong_protection,
         "run {AshOnetime.Recovery.Run, protection: :perform}",
         "run {AshOnetime.Recovery.Run, protection: :other}", ~r/for this protection/},
        {:recovery_boundary, :protected_recovery, "  onetime do\n", @protected_reads,
         ~r/recovery actions cannot themselves be protected/},
        {:recovery_boundary, :protected_pending, "  onetime do\n", @protected_pending,
         ~r/recovery actions cannot themselves be protected/},
        {:recovery_context_callbacks, :recovery_context_callbacks,
         "context AshOnetime.Test.ClaimRecovery", "context AshOnetime.Test.ClaimRecovery.Codec",
         ~r/missing callbacks.*version: 0.*capture: 2.*authorize: 2.*finalize: 3/},
        {:recovery_external_only, :recovery_external_only,
         "external_effect AshOnetime.Test.ClaimRecovery\n      external_lock_timeout_ms 1500", "",
         ~r/requires external_effect/}
      ] do
    option =
      case name do
        :recovery_external_only ->
          nil

        :recovery_context_callbacks ->
          :context

        name ->
          if String.contains?(Atom.to_string(name), "pending"), do: :pending, else: :action
      end

    @tag tag
    test "recovery declaration refuses #{name}" do
      resource = Module.concat(__MODULE__, Fixture)

      on_exit(fn ->
        :code.purge(resource)
        :code.delete(resource)
      end)

      source = ClaimRecovery.source(resource, "public", 1, true)
      modified = String.replace(source, unquote(from), unquote(to))
      refute modified == source

      error =
        assert_raise Spark.Error.DslError, unquote(Macro.escape(message)), fn ->
          compile_annotated(modified)
        end

      assert_recovery_location(error, modified, unquote(option))
    end
  end

  # Spark records source annotations only when debug info is on, and mix test
  # compiles with it off, so the refused declaration is compiled with it on.
  defp compile_annotated(source) do
    previous = Code.compiler_options(debug_info: true)

    try do
      Code.compile_string(source, __ENV__.file)
    after
      Code.compiler_options(previous)
    end
  end

  defp assert_recovery_location(_error, _source, nil), do: :ok

  defp assert_recovery_location(error, source, option) do
    {_line, expected_line} =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.drop_while(fn {line, _index} -> String.trim(line) != "recovery do" end)
      |> Enum.find(fn {line, _index} ->
        String.starts_with?(String.trim(line), "#{option} ")
      end)

    assert error.path == [:onetime, :protect, :perform, :recovery, option]
    assert :erl_anno.line(error.location) == expected_line
  end
end

for partitions <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.ClaimRecoveryTest,
              "Claims#{partitions || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false

    alias AshOnetime.Canonical.Decoder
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
          Process.put({ClaimRecovery.Policy, :observer}, parent)

          result =
            runtime_transaction(c, fn ->
              recover(c, id)
            end)

          send(parent, {:done, self(), result})
        end)

      assert_receive {:recovery_policy, true}, 5000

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

    @tag :recovery_owner_authorize
    test "policy, ownership, tenant and foreign row locks cannot reveal or grant a claim", c do
      id = abandon(c, "foreign", :before_execute)

      assert {:error, %Ash.Error.Forbidden{}} = recover(c, id, actor: actor("owner", false))
      assert recovery_error(recover(c, id, actor: actor("other"))) == :claim_not_found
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
      assert System.monotonic_time(:millisecond) - now < 1000
      assert locked == missing
      assert locked.code == :claim_not_found
      assert attempt(c, id) == 1
      send(locker, {:release, reference})
      assert_receive {:DOWN, ^monitor, :process, ^locker, :normal}, 5000
    end

    @tag :recovery_foreign_repo
    test "foreign Repo module is refused before authorize or a claim read", c do
      id = abandon(c, "foreign-repo", :before_execute)
      previous = Repo.get_dynamic_repo()

      _repo = connection!(c, :runtime, 2, name: ClaimRecovery.ForeignRepo)
      Process.put({ClaimRecovery.Policy, :observer}, self())
      assert recovery_error(recover(c, id, repo: ClaimRecovery.ForeignRepo)) == :invalid_request
      refute_received {:recovery_policy, _}
      assert Repo.get_dynamic_repo() == previous
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    @tag :recovery_foreign_repo
    test "foreign Repo instance is refused by PID, by name, and as the dynamic default", c do
      id = abandon(c, "foreign-instance", :before_execute)
      name = Module.concat(__MODULE__, ForeignInstance)
      foreign = connection!(c, :runtime, 2, name: name, repo_module: ClaimRecovery.ForeignRepo)
      reference = observe_recovery_queries(c)
      Process.put({ClaimRecovery.Policy, :observer}, self())

      assert {:error, %Ash.Error.Invalid{}} = refused = recover(c, id, repo: foreign)
      assert_error(refused, :invalid_request)
      assert_error(recover(c, id, repo: name), :invalid_request)

      previous = Repo.put_dynamic_repo(foreign)

      try do
        assert_error(recover(c, id, repo: nil), :invalid_request)
      after
        Repo.put_dynamic_repo(previous)
      end

      refute_received {:recovery_policy, _}
      refute_received {:recovery_query, ^reference, _, _, _, _}
      assert attempt(c, id) == 1
    end

    test "recovery uses the actor, tenant and shared Repo from the Ash scope", c do
      id = abandon(c, "scoped-recovery", :before_execute)
      runtime_repo = c.runtime_repo
      scope = %{actor: actor(), tenant: "tenant-a", authorize?: false}

      opts = [scope: scope, context: %{shared: %{data_layer: %{repo: runtime_repo}}}]
      assert {:ok, %{claim_id: ^id}} = AshOnetime.Recovery.state(c.resource, :perform, id, opts)

      Process.put({ClaimRecovery.Policy, :observer}, self())

      opts = [scope: %{scope | actor: actor("blocked", false)}, context: opts[:context]]

      assert {:error, %Ash.Error.Forbidden{}} =
               AshOnetime.Recovery.state(c.resource, :perform, id, opts)

      assert_received {:recovery_policy, _}
    end

    test "a foreign Repo in shared context is refused before policy or claim lookup", c do
      id = abandon(c, "shared-repo", :before_execute)
      connection!(c, :runtime, 2, name: ClaimRecovery.ForeignRepo)
      reference = observe_recovery_queries(c)
      Process.put({ClaimRecovery.Policy, :observer}, self())

      assert_error(
        state(c, id, context: %{shared: %{data_layer: %{repo: ClaimRecovery.ForeignRepo}}}),
        :invalid_request
      )

      refute_received {:recovery_policy, _}
      refute_received {:recovery_query, ^reference, _, _, _, _}
    end

    test "authorized callers get the same Ash error for an undeclared protection or absent claim",
         c do
      id = Ecto.UUID.generate()
      declared = state(c, id)
      undeclared = AshOnetime.Recovery.state(c.resource, :missing, id, options(c, []))

      assert {:error, %Ash.Error.Forbidden{} = undeclared_error} = undeclared
      assert {:error, %Ash.Error.Forbidden{} = declared_error} = declared
      assert_error(undeclared, :claim_not_found)
      assert error_leaf(declared) == error_leaf(undeclared)
      assert Exception.message(declared_error) == Exception.message(undeclared_error)
    end

    test "invalid recovery options return fixed package errors", c do
      id = Ecto.UUID.generate()

      for opts <- [[context: nil], [context: %{shared: nil, data_layer: []}], [:wrong]] do
        assert {:error, %Ash.Error.Invalid{}} =
                 result = AshOnetime.Recovery.state(c.resource, :perform, id, opts)

        assert_error(result, :invalid_request)
      end

      assert_error(pending(c, limit: 101), :invalid_request)
    end

    test "atom and string tenant identities have distinct persisted bindings", c do
      id = abandon(c, "atom-tenant", :before_execute, actor(), :tenant_a)

      assert {:ok, %{claim_id: ^id}} = state(c, id, tenant: :tenant_a)
      assert_error(state(c, id, tenant: "tenant_a"), :claim_not_found)
      assert [[_, encoded, _, _, _]] = binding_columns(c, id)
      assert {:ok, ["atom", "tenant_a"]} = Decoder.decode(encoded)
    end

    test "admission and recovery honor Ash's schema override", c do
      resource = Module.concat(__MODULE__, RoutedResource)
      compile_resource(resource, "public")

      on_exit(fn ->
        :code.purge(resource)
        :code.delete(resource)
      end)

      target = %{data_layer: %{schema: c.schema}}
      parent = self()
      reference = make_ref()

      {caller, monitor} =
        StoreCase.start_monitored_worker(fn ->
          Repo.put_dynamic_repo(c.runtime_repo)
          ClaimRecovery.mode({:after_execute, parent, reference})
          ClaimRecovery.action(resource, "routed-claim", actor(), "tenant-a", target)
        end)

      assert_receive {:recovery_pause, ^reference, id, _, _, _}, 5000
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 5000
      assert ExternalPeer.calls(c.schema) == [["execute", id]]
      assert attempt(c, id) == 1

      assert {:ok, %{claim_id: ^id}} =
               state(%{c | resource: resource}, id,
                 context: %{data_layer: %{schema: c.schema, repo: c.runtime_repo}}
               )

      assert {:ok, %{ids: [^id]}} =
               pending(%{c | resource: resource},
                 context: %{data_layer: %{schema: c.schema, repo: c.runtime_repo}}
               )

      previous = Repo.put_dynamic_repo(c.runtime_repo)

      try do
        assert {:ok, %{ids: [^id]}} =
                 resource
                 |> Ash.ActionInput.for_action(:open_claims, %{limit: 25},
                   actor: actor(),
                   tenant: "tenant-a",
                   context: target
                 )
                 |> Ash.run_action(authorize?: true)
      after
        Repo.put_dynamic_repo(previous)
      end
    end

    @tag :recovery_repo_transaction
    test "a different dynamic repo inside the caller transaction is refused before a claim read",
         c do
      id = abandon(c, "different-instance", :before_execute)
      reference = observe_recovery_queries(c)
      Process.put({ClaimRecovery.Policy, :observer}, self())
      assert Repo.get_dynamic_repo() == Repo

      assert {:ok, refusal} =
               Repo.transaction(fn ->
                 assert Repo.get_dynamic_repo() == Repo
                 assert Repo.in_transaction?()
                 recover(c, id)
               end)

      assert recovery_error(refusal) == :invalid_request
      refute_received {:recovery_policy, _}
      refute_received {:recovery_query, ^reference, _, _, _, _}
      assert Repo.get_dynamic_repo() == Repo
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    test "a PID override outside a transaction routes the caller, grant, and outcome", c do
      id = abandon(c, "explicit-instance", :before_execute)
      reference = observe_recovery_queries(c)
      runtime_repo = c.runtime_repo
      ClaimRecovery.mode(:unknown)
      refute Repo.in_transaction?()
      assert Repo.get_dynamic_repo() == Repo

      assert_error(recover(c, id, repo: runtime_repo), :outcome_unknown)

      assert_receive {:recovery_query, ^reference, :grant, ^runtime_repo, _, _}
      assert_receive {:recovery_query, ^reference, :caller, ^runtime_repo, _, _}
      assert_receive {:recovery_query, ^reference, :outcome, ^runtime_repo, _, _}
      assert Repo.get_dynamic_repo() == Repo
      assert attempt(c, id) == 2
      assert outcomes(c, id) == [[2, "held"]]
      assert ExternalPeer.calls(c.schema) == [["recover", id]]
    end

    test "NULL ownership is invisible by id but the original key can recover without backfill",
         c do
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
      Process.put({ClaimRecovery, :capture}, :legacy_caller_has_no_context)
      assert {:ok, 42} = original(c, "legacy")

      assert_receive {:recovery_input,
                      %{claim_id: ^id, binding: nil, subject: %Ash.ActionInput{}}}

      assert [[nil, nil, nil, nil, nil]] = binding_columns(c, id)
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
    end

    test "the original-key retry and ambiguous execute both supply the current subject", c do
      id = abandon(c, "same-request", :after_execute)
      assert_error(original(c, "same-request", actor("other")), :claim_not_found)
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == [["execute", id]]

      Process.put({ClaimRecovery, :observe}, self())
      assert {:ok, 42} = original(c, "same-request")

      assert_receive {:recovery_input,
                      %{
                        claim_id: ^id,
                        attempt: 2,
                        binding: %{"owner" => "owner"},
                        subject: %Ash.ActionInput{}
                      }}

      ClaimRecovery.mode(:ambiguous_execute)
      assert {:ok, 42} = original(c, "ambiguous")

      assert_receive {:recovery_input,
                      %{attempt: 1, binding: %{"owner" => "owner"}, subject: %Ash.ActionInput{}}}
    end

    @tag :recovery_pending_tenant
    test "pending uses SQL tenant scope, skips refused rows and advances the bounded cursor", c do
      refused = abandon(c, "refused", :before_execute, actor("other"))
      _other_tenant = abandon(c, "other-tenant", :before_execute, actor(), "tenant-b")
      owned = abandon(c, "owned", :before_execute)

      assert {:ok, %{ids: [], next: cursor}} = pending(c, limit: 1)
      assert {:ok, <<digest::binary-size(32)>>} = Base.url_decode64(cursor, padding: false)
      assert :binary.match(digest, Ecto.UUID.dump!(refused)) == :nomatch
      assert {:ok, %{ids: [^owned], next: nil}} = pending(c, limit: 1, after: cursor)
      assert attempt(c, refused) == 1
      assert attempt(c, owned) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    @tag :recovery_unowned_cursor
    @tag :recovery_cursor_limit
    @tag :recovery_owned_indexes
    test "pending skips unowned claims and the cursor lookup returns no unowned rows", c do
      compile_resource(c.resource, c.schema, 1, false)

      unowned =
        try do
          abandon(c, "unowned-page", :before_execute)
        after
          compile_resource(c.resource, c.schema)
        end

      owned = abandon(c, "owned-page", :before_execute)
      assert [[context, _tenant, _codec, _response, digest]] = binding_columns(c, unowned)
      assert {:ok, %{"version" => 0}} = Decoder.decode(context)

      reference = observe_recovery_queries(c)
      cursor = Base.url_encode64(digest, padding: false)
      result = pending(c, after: cursor)

      assert_receive {:recovery_query, ^reference, :cursor, _, sql, {:ok, cursor_result}}
      assert cursor_result.rows == []
      assert sql =~ "LIMIT 2"
      assert recovery_error(result) == :invalid_request
      refute_received {:recovery_query, ^reference, :page, _, _, _}

      assert {:ok, %{ids: [^owned], next: nil}} = pending(c, limit: 1)
      assert_receive {:recovery_query, ^reference, :page, _, _, {:ok, page_result}}
      assert page_result.num_rows == 1

      context_hex = Base.encode16(context, case: :lower)

      predicates = recovery_index_predicates(c)
      assert length(predicates) == 2

      for predicate <- predicates do
        assert predicate =~ "recovery_context <>" and predicate =~ context_hex
      end
    end

    @tag :recovery_binding_vocabulary
    test "context capture refuses new atoms before an external claim is admitted", c do
      name = "claim_recovery_#{System.unique_integer([:positive])}"
      atom = String.to_atom(name)
      refute cold_atom?(name)
      Process.put({ClaimRecovery, :capture}, %{"bad" => [atom]})
      assert recovery_error(original(c, "bad-context")) == :recovery_context_invalid
      assert scalar(c.runtime_repo, "SELECT count(*) FROM #{claims(c)}") == 0
      assert ExternalPeer.calls(c.schema) == []
    end

    @tag :recovery_binding_version
    test "an unsupported persisted context version is refused before the grant", c do
      id = abandon(c, "old-context", :before_execute)
      Process.put({ClaimRecovery, :version}, 2)
      assert recovery_error(recover(c, id)) == :claim_not_found
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == []
    end

    @tag :recovery_binding_shape
    test "the database refuses a partially populated admission binding", c do
      id = abandon(c, "bound", :before_execute)

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               SQL.query(
                 c.runtime_repo,
                 """
                 INSERT INTO #{claims(c)} (
                   id,logical_partition,operation_hash,scope_hash,key_hash,fingerprint,
                   admitted_at,inserted_at,retain_until,response_retain_until,effect_local,
                   effect_attempt,recovery_tenant,recovery_codec,recovery_response_digest,
                   recovery_binding_digest
                 )
                 SELECT $2::uuid,logical_partition,operation_hash,scope_hash,sha256(uuid_send($2::uuid)),
                   fingerprint,transaction_timestamp(),transaction_timestamp(),retain_until,
                   response_retain_until,effect_local,effect_attempt,recovery_tenant,recovery_codec,
                   recovery_response_digest,recovery_binding_digest
                 FROM #{claims(c)} WHERE id=$1
                 """,
                 [Ecto.UUID.dump!(id), Ecto.UUID.dump!(Ecto.UUID.generate())]
               )
    end

    for {column, changed} <- [
          {"recovery_context", "decode('ff','hex')"},
          {"recovery_tenant", "decode('ff','hex')"},
          {"recovery_codec", "'changed'"},
          {"recovery_response_digest", "sha256('changed'::bytea)"},
          {"recovery_binding_digest", "sha256('changed'::bytea)"}
        ] do
      @tag String.to_atom("recovery_immutable_#{column}")
      test "the admitted #{column} is immutable", c do
        id = abandon(c, "immutable", :before_execute)
        assert [[context, tenant, tag, response, digest]] = binding_columns(c, id)
        assert is_binary(context) and is_binary(tenant) and is_binary(tag)
        assert byte_size(response) == 32 and byte_size(digest) == 32

        assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
                 SQL.query(
                   c.runtime_repo,
                   "UPDATE #{claims(c)} SET #{unquote(column)}=#{unquote(changed)} WHERE id=$1",
                   [Ecto.UUID.dump!(id)]
                 )
      end
    end

    @tag :recovery_lock_binding
    test "the caller rechecks the admitted binding after the committed grant", c do
      id = abandon(c, "binding-race", :before_execute)
      reference = pause_grant(c)
      parent = self()

      {caller, monitor} =
        StoreCase.start_monitored_worker(fn ->
          send(parent, {:done, self(), recover(c, id)})
        end)

      assert_receive {:grant_committed, ^reference, grant_worker}, 5000

      {:ok, _} =
        owner_replica(c, fn ->
          SQL.query!(
            c.owner_repo,
            "UPDATE #{claims(c)} SET recovery_binding_digest=sha256('changed'::bytea) WHERE id=$1",
            [Ecto.UUID.dump!(id)]
          )
        end)

      send(grant_worker, {:resume_grant, reference})
      assert_receive {:done, ^caller, returned}, 5000
      assert recovery_error(returned) == :claim_not_found
      assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 5000
      assert ExternalPeer.calls(c.schema) == []
    end

    @tag :recovery_peer_only
    test "absence is a new verdict on each recovery and never dispatches execute", c do
      id = abandon(c, "absent", :before_execute)
      assert {:ok, %{state: :unresolved, attempt: 1}} = state(c, id)
      assert {:ok, %{state: :absent_proven, attempt: 2}} = recover(c, id)
      assert ExternalPeer.calls(c.schema) == [["recover", id]]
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
          {:encode, :response_codec_failed},
          {{:reenter, "finalize"}, :request_in_progress}
        ] do
      @tag recovery_finalize_reentry: match?({:reenter, _}, mode)
      test "finalize #{inspect(mode)} rolls back local writes and holds the attempt", c do
        id = abandon(c, "finalize", :after_execute)
        ClaimRecovery.mode(unquote(Macro.escape(mode)))
        assert recovery_error(recover(c, id)) == unquote(code)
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

    @tag :recovery_complete_without_grant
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
      reference = observe_transactions()
      assert {:ok, %{state: :finalized, attempt: 2, response: 42}} = recover(c, id)
      assert_receive {:begin_recovery_transaction, ^reference}
      refute_received {:begin_recovery_transaction, ^reference}
      assert ExternalPeer.calls(c.schema) == [["execute", id], ["recover", id]]
    end

    @tag :recovery_response_expiry
    test "an expired response is never decoded or reopened", c do
      assert {:ok, 42} = original(c, "expired")
      assert [["execute", id]] = ExternalPeer.calls(c.schema)

      age_claim(c, id, retain: "transaction_timestamp()+interval '1 day'")
      Process.put({ClaimRecovery.Codec, :decode_observer}, self())
      assert recovery_error(recover(c, id)) == :response_expired
      refute_received :decoded
      assert {:ok, %{rows: [[1]]}} = step(c, "ash_onetime_expire_responses", "100")
      assert_error(recover(c, id), :response_expired)
      refute_received :decoded
      assert attempt(c, id) == 1
      assert ExternalPeer.calls(c.schema) == [["execute", id]]
    end

    @tag :recovery_response_binding
    test "changed response declaration rolls back finalization and holds the attempt", c do
      id = abandon(c, "contract", :after_execute)
      compile_resource(c.resource, c.schema, 2)

      try do
        assert recovery_error(recover(c, id)) == :response_contract_mismatch
        assert outcomes(c, id) == [[2, "held"]]
        assert ExternalPeer.count(c.schema, "external_local_effects") == 0
      after
        compile_resource(c.resource, c.schema)
      end
    end

    defp cold_atom?(name) do
      code = """
      try do
        String.to_existing_atom(hd(System.argv()))
        IO.write("present")
      rescue
        ArgumentError -> IO.write("missing")
      end
      """

      {output, 0} = System.cmd("elixir", ["--erl", "+S 1", "-e", code, "--", name])
      output == "present"
    end

    defp observe_recovery_queries(c) do
      reference = make_ref()
      observer = self()
      claims = claims(c)
      ledger = rel(c, "ash_onetime_effect_outcomes")

      :ok =
        :telemetry.attach(
          reference,
          Repo.config()[:telemetry_prefix] ++ [:query],
          fn _, _, metadata, _ ->
            query = to_string(metadata.query)

            case recovery_query_kind(query, claims, ledger) do
              nil ->
                :ok

              kind ->
                send(
                  observer,
                  {:recovery_query, reference, kind, Repo.get_dynamic_repo(), query,
                   metadata.result}
                )
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(reference) end)
      reference
    end

    defp recovery_query_kind(query, claims, ledger) do
      cond do
        String.starts_with?(query, "UPDATE #{claims} SET effect_attempt=") -> :grant
        String.starts_with?(query, "INSERT INTO #{ledger}") -> :outcome
        String.contains?(query, "FOR NO KEY UPDATE OF claims") -> :caller
        String.starts_with?(query, "SELECT admitted_at,id") -> :cursor
        String.contains?(query, "ORDER BY claims.admitted_at, claims.id") -> :page
        String.contains?(query, "FROM #{claims} claims") -> :read
        true -> nil
      end
    end

    defp recovery_index_predicates(c) do
      SQL.query!(
        c.runtime_repo,
        """
        SELECT pg_get_expr(i.indpred, i.indrelid)
        FROM pg_index i
        JOIN pg_class idx ON idx.oid=i.indexrelid
        WHERE i.indrelid=$1::text::regclass AND idx.relname IN (
          'ash_onetime_idempotency_claims_pending_index',
          'ash_onetime_idempotency_claims_recovery_cursor_index'
        )
        """,
        [claims(c)]
      ).rows
      |> List.flatten()
    end

    defp observe_transactions do
      reference = make_ref()
      parent = self()

      :ok =
        :telemetry.attach(
          reference,
          Repo.config()[:telemetry_prefix] ++ [:query],
          fn _, _, metadata, _ ->
            if String.downcase(to_string(metadata.query)) == "begin" do
              send(parent, {:begin_recovery_transaction, reference})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(reference) end)
      reference
    end

    defp pause_grant(c) do
      reference = make_ref()
      parent = self()
      relation = claims(c)

      :ok =
        :telemetry.attach(
          reference,
          Repo.config()[:telemetry_prefix] ++ [:query],
          fn _, _, metadata, _ ->
            query = metadata.query |> to_string() |> String.downcase()

            if String.starts_with?(query, "update #{relation} set effect_attempt=") do
              Process.put(reference, true)
            end

            if query == "commit" and Process.delete(reference) do
              send(parent, {:grant_committed, reference, self()})

              receive do
                {:resume_grant, ^reference} -> :ok
              after
                5000 -> :ok
              end
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(reference) end)
      reference
    end

    defp compile_resource(
           resource,
           schema,
           revision \\ 1,
           recovery? \\ Code.ensure_loaded?(AshOnetime.Recovery.Run)
         ) do
      if Code.ensure_loaded?(resource) do
        :code.purge(resource)
        :code.delete(resource)
      end

      # Ash also compiles the resource's Inspect implementation.
      modules =
        resource
        |> ClaimRecovery.source(schema, revision, recovery?)
        |> Code.compile_string()

      assert List.keymember?(modules, resource, 0)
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

    # Each code's documented Ash class (documentation/reference/errors.md) wraps it.
    defp assert_error(result, code) do
      Ash.Test.assert_has_error(result, ash_class(code), &match?(%Error{code: ^code}, &1), [])
    end

    defp ash_class(:claim_not_found), do: Ash.Error.Forbidden
    defp ash_class(:outcome_unknown), do: Ash.Error.Unknown
    defp ash_class(_code), do: Ash.Error.Invalid

    defp recovery_error({:error, error}), do: Error.code(error)
    defp recovery_error(_success), do: nil
    defp error_leaf({:error, %Error{} = error}), do: error

    defp error_leaf({:error, %{errors: errors}}),
      do: Enum.find(errors, &match?(%Error{}, &1)) |> Map.take([:code, :message, :details])
  end
end
