# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Store.Postgres do
  @moduledoc false

  @behaviour AshOnetime.Store

  alias AshOnetime.Install
  alias AshOnetime.Maintenance.Deadline
  alias AshOnetime.Recovery.Binding
  alias AshOnetime.Store.{Claim, Result}
  alias AshOnetime.Store.Claim.Request
  alias Ecto.Adapters.SQL

  require Install

  @owned_recovery_context Binding.owned_context_predicate()
  @idempotency_columns ~w(id logical_partition operation_hash scope_hash key_hash fingerprint state response_partition response_codec response_digest hold_reference admitted_at retain_until inserted_at effect_local effect_attempt response_retain_until response_expired_at recovery_context recovery_tenant recovery_codec recovery_response_digest recovery_binding_digest)
  @payload_ceiling 16_777_216
  @max_retention_seconds 2_147_483_647
  @max_codec_bytes 128
  @committed_claim_timeout 30_000
  # Preserve the independent worker cutoff even when a statement uses the full server bound.
  @worker_ecto_timeout 36_000
  @ecto_query_timeout 15_000
  # Headroom under the worker kill so a contended claim lock fails with :lock_timeout
  # (mapped to :request_in_progress) rather than the parent's :worker_timeout (ADR-0010).
  @max_claim_lock_timeout 25_000
  @default_logical_partition "global"
  @max_logical_partition_bytes 255
  @phase_key {__MODULE__, :admission_phase}
  @query_deadline_key {__MODULE__, :query_deadline}
  @arm_statement_timeout """
  WITH previous AS MATERIALIZED (
    SELECT setting::bigint AS milliseconds
    FROM pg_catalog.pg_settings WHERE name = 'statement_timeout'
  )
  SELECT milliseconds
  FROM previous
  CROSS JOIN LATERAL pg_catalog.set_config(
    'statement_timeout', LEAST($1::bigint, COALESCE(NULLIF(milliseconds, 0), $1::bigint))::text, true
  ) AS armed(setting)
  """
  @restore_statement_timeout "SELECT pg_catalog.set_config('statement_timeout', $1::text, true)"

  @routine_schema_placeholder "\"__ash_onetime_routines__\""
  # rule:operation-hash-select
  @logical_key_predicate "logical_partition = $1 AND operation_hash = $2 AND scope_hash = $3 AND key_hash = $4"
  # rule:operation-hash-completion
  @completion_key_predicate "logical_partition = $4 AND operation_hash = $5 AND scope_hash = $6 AND key_hash = $7"

  # Nonce cleanup takes this class with the bound relation's OID exclusively; admission shares it.
  @nonce_bound_lock_class 0x414F4E42

  defmodule Target do
    @moduledoc false

    @enforce_keys [:repo_module, :dynamic_repo, :logical_partition, :install]
    defstruct [
      :repo_module,
      :dynamic_repo,
      :prefix,
      :install,
      :logical_partition,
      :query_timeout,
      context_multitenant?: false
    ]

    @type t :: %__MODULE__{
            repo_module: Ecto.Repo.t(),
            dynamic_repo: atom() | pid(),
            prefix: binary() | nil,
            install: module() | nil,
            logical_partition: binary(),
            query_timeout: timeout() | nil,
            context_multitenant?: boolean()
          }
  end

  @doc false
  def routine_schema(table_schema) when is_binary(table_schema) do
    digest = :crypto.hash(:sha256, table_schema) |> Base.encode16(case: :lower)
    "ash_onetime_" <> binary_part(digest, 0, 48)
  end

  @spec for_repo(Ecto.Repo.t(), binary() | nil, keyword()) :: Target.t()
  def for_repo(repo, prefix \\ nil, options \\ [])

  def for_repo(repo, prefix, options) when is_atom(repo) and is_list(options) do
    # mutation sentinel: for-repo-prefix-bound
    # target/2 already fails closed on an over-long context-tenant prefix. This is the parallel
    # construction path, the shared entry used by maintenance, so it enforces the same
    # NAMEDATALEN bound here. Without it, a caller passing a >63-byte prefix would be silently
    # truncated by PostgreSQL and routed to the wrong tenant's physical schema (a cross-tenant
    # isolation failure), so fail closed instead.
    # rule:for-repo-prefix-bound
    unless is_nil(prefix) or valid_prefix?(prefix) do
      raise ArgumentError,
            "ash_onetime schema prefix must be nil or a 1..63-byte binary; " <>
              "PostgreSQL silently truncates identifiers at NAMEDATALEN (63 bytes)"
    end

    logical_partition = Keyword.get(options, :logical_partition, @default_logical_partition)

    unless valid_logical_partition?(logical_partition) do
      raise ArgumentError,
            "ash_onetime logical partition must be a valid 1..#{@max_logical_partition_bytes}-byte UTF-8 binary"
    end

    # rule:dynamic-repo
    %Target{
      repo_module: repo,
      dynamic_repo: repo.get_dynamic_repo(),
      prefix: admission_prefix(prefix, options[:install]),
      install: options[:install],
      logical_partition: logical_partition
    }
  end

  @spec target(Ash.Resource.t(), keyword()) :: {:ok, Target.t()} | Result.t()
  def target(resource, options \\ []) when is_atom(resource) and is_list(options) do
    repo = AshPostgres.DataLayer.Info.repo(resource, :mutate)
    context = Keyword.get(options, :data_layer_context) || %{}
    context_multitenant? = Ash.Resource.Info.multitenancy_strategy(resource) == :context
    logical_partition = Keyword.get(options, :logical_partition, @default_logical_partition)

    default_prefix =
      if context_multitenant?,
        do: options[:tenant],
        else: AshPostgres.DataLayer.Info.schema(resource)

    prefix = options[:prefix] || action_schema(context, options[:action_type]) || default_prefix

    with true <- (is_nil(prefix) and not context_multitenant?) or valid_prefix?(prefix),
         true <- valid_logical_partition?(logical_partition),
         {:ok, dynamic_repo} <- resolve_repo(repo, context[:repo]) do
      {:ok,
       %Target{
         repo_module: repo,
         dynamic_repo: dynamic_repo,
         prefix: admission_prefix(prefix, AshOnetime.Resource.Info.install(resource)),
         install: AshOnetime.Resource.Info.install(resource),
         logical_partition: logical_partition,
         context_multitenant?: context_multitenant?
       }}
    else
      false -> Result.failure(:missing_prefix, :not_started, :not_applicable)
      {:error, reason} -> Result.failure(reason, :not_started, :not_applicable)
    end
  rescue
    _exception -> Result.failure(:invalid_request, :not_started, :not_applicable)
  end

  defp admission_prefix(nil, install) when not is_nil(install), do: "public"
  defp admission_prefix(prefix, _install), do: prefix

  defp verify_install(target) do
    Install.when_enforced do
      case Install.Server.admit(target) do
        :ok -> :ok
        # rule:maintenance-registration
        {:error, reason} -> {:error, Result.failure(reason, :not_started, :not_applicable)}
      end
    else
      :ok
    end
  end

  # Native update and destroy use the tenant or configured schema for writes.
  defp action_schema(_context, action_type) when action_type in [:update, :destroy], do: nil
  defp action_schema(context, _action_type), do: context[:schema]

  defp resolve_repo(repo, override) do
    default? = override in [nil, repo]
    instance = if default?, do: repo.get_dynamic_repo(), else: override
    owner = instance_repo(instance)

    # AshPostgres calls the selected Repo module, which uses its own dynamic Repo.
    # The ledger follows the declared module and accepts only its instances.
    # rule:recovery-foreign-repo
    cond do
      allowed_repo_name?(override, repo) and owner == {:ok, repo} -> {:ok, instance}
      default? and owner == :unavailable -> {:error, :checkout_unavailable}
      true -> {:error, :invalid_request}
    end
  end

  defp allowed_repo_name?(name, repo) when is_atom(name) and name not in [nil, repo],
    do: not (Code.ensure_loaded?(name) and function_exported?(name, :__adapter__, 0))

  defp allowed_repo_name?(_name, _repo), do: true

  defp instance_repo(instance) when is_atom(instance) or is_pid(instance) do
    if pid = GenServer.whereis(instance) do
      {:ok, Ecto.Adapter.lookup_meta(pid).repo}
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp instance_repo(_instance), do: :invalid

  @impl AshOnetime.Store
  def claim(%Target{} = target, %Request{} = request) do
    callback = fn ->
      case transaction_preconditions(target) do
        :ok -> claim_attempt(target, request, 0)
        {:error, %Result{} = result} -> result
      end
    end

    with :ok <- verify_install(target),
         :ok <- validate_request(request) do
      with_checkout(target, callback)
    else
      {:error, %Result{} = result} -> result
      {:error, reason} -> Result.failure(reason, :not_started, :open)
    end
  end

  def claim(_target, _request),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @impl AshOnetime.Store
  def claim_committed(
        %Target{} = target,
        %Request{strategy: strategy} = request,
        options
      )
      when strategy in [:idempotency, :one_time_nonce] and is_list(options) do
    lock_timeout_ms = Keyword.get(options, :lock_timeout_ms)
    :ok = validate_claim_lock_timeout(lock_timeout_ms)
    # rule:reserve-external-kind
    request =
      if request.strategy == :idempotency, do: %{request | effect_local: false}, else: request

    case verify_install(target) do
      :ok -> commit_claim(target, request, lock_timeout_ms)
      {:error, %Result{} = result} -> result
    end
  rescue
    _exception -> Result.failure(:checkout_unavailable, :not_started, :not_applicable)
  catch
    _kind, _reason -> Result.failure(:checkout_unavailable, :not_started, :not_applicable)
  end

  def claim_committed(_target, _request, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  def grant_recovery(%Target{} = target, %Claim{recovery_binding: %Binding{}} = claim, options) do
    lock_timeout_ms = Keyword.fetch!(options, :lock_timeout_ms)

    case validate_claim_lock_timeout(lock_timeout_ms) do
      :ok -> commit_claim(target, claim, lock_timeout_ms)
      {:error, %Result{} = result} -> result
    end
  end

  defp commit_claim(target, request, lock_timeout_ms) do
    parent = self()
    message_ref = make_ref()

    {worker, monitor_ref} =
      spawn_monitor(fn ->
        result = committed_claim_transaction(target, request, lock_timeout_ms)
        send(parent, {message_ref, result})
      end)

    receive_committed_claim(worker, monitor_ref, message_ref)
  end

  @impl AshOnetime.Store
  def record_outcome_committed(
        %Target{} = target,
        %Claim{strategy: :idempotency, effect_attempt: attempt} = claim,
        outcome,
        options
      )
      when is_integer(attempt) and attempt >= 1 and outcome in [:held, :absent_proven] and
             is_list(options) do
    lock_timeout_ms = Keyword.get(options, :lock_timeout_ms, 2_000)

    case validate_claim_lock_timeout(lock_timeout_ms) do
      :ok ->
        parent = self()
        started = System.monotonic_time()
        message_ref = make_ref()

        {worker, monitor_ref} =
          spawn_monitor(fn ->
            result = committed_outcome_transaction(target, claim, outcome, lock_timeout_ms)
            report_abandoned_outcome(parent, result, started, options)
            send(parent, {message_ref, result})
          end)

        receive_committed_claim(
          worker,
          monitor_ref,
          message_ref,
          (lock_timeout_ms || 2_000) + 5_000
        )

      {:error, %Result{} = failure} ->
        failure
    end
  rescue
    _ -> Result.failure(:outcome_unrecorded, :unknown, :unknown)
  catch
    _, _ -> Result.failure(:outcome_unrecorded, :unknown, :unknown)
  end

  def record_outcome_committed(_target, _claim, _outcome, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp committed_outcome_transaction(target, claim, outcome, lock_timeout_ms) do
    target = %{target | query_timeout: nil}

    with_dynamic_repo(target, fn ->
      with_worker_deadline(target, fn ->
        outcome_transaction(target, claim, outcome, lock_timeout_ms)
      end)
    end)
  end

  defp outcome_transaction(target, claim, outcome, lock_timeout_ms) do
    target.repo_module.transaction(
      fn -> insert_outcome(target, claim, outcome, lock_timeout_ms) end,
      timeout: @worker_ecto_timeout
    )
    |> committed_transaction_result()
  end

  # The table identifier is quoted, the column variants are fixed, and values use parameters.
  # sobelow_skip ["SQL.Query"]
  defp insert_outcome(target, claim, outcome, lock_timeout_ms) do
    # rule:outcome-worker-timeout
    with :ok <- arm_claim_lock_timeout(target, lock_timeout_ms),
         {:ok, %{rows: [[hash_claims]]}} <-
           dispatched_query(
             target,
             "SELECT relkind='p' FROM pg_catalog.pg_class WHERE oid=pg_catalog.to_regclass($1)",
             [relation(target, "ash_onetime_effect_outcomes")]
           ) do
      columns = if hash_claims, do: "operation_hash, logical_partition, ", else: ""
      parameters = if hash_claims, do: [claim.operation_hash, claim.logical_partition], else: []
      count = length(parameters)
      values = if hash_claims, do: "$1, $2, ", else: ""

      sql =
        "INSERT INTO #{relation(target, "ash_onetime_effect_outcomes")} (#{columns}claim_id,attempt,outcome,recorded_at) VALUES (#{values}$#{count + 1}::uuid,$#{count + 2},$#{count + 3},statement_timestamp())"

      # rule:outcome-insert-attempt
      parameters =
        parameters ++ [dump_uuid(claim.id), claim.effect_attempt, Atom.to_string(outcome)]

      outcome_insert_result(target, claim, store_query(target, sql, parameters))
    else
      {:error, %Result{} = failure} ->
        target.repo_module.rollback(%{failure | reason: :outcome_unrecorded})

      _ ->
        target.repo_module.rollback(Result.failure(:outcome_unrecorded, :sent, :rolled_back))
    end
  end

  defp outcome_insert_result(_target, claim, {:ok, %{num_rows: 1}}),
    do: Result.success(:processing, claim: claim)

  defp outcome_insert_result(
         target,
         _claim,
         {:error, %Postgrex.Error{postgres: %{pg_code: "23505"}}}
       ),
       do: target.repo_module.rollback(Result.failure(:store_invariant, :sent, :rolled_back))

  defp outcome_insert_result(target, _claim, {:error, error}),
    do: target.repo_module.rollback(%{classify_query_error(error) | reason: :outcome_unrecorded})

  defp outcome_insert_result(target, _claim, _result),
    do: target.repo_module.rollback(Result.failure(:outcome_unrecorded, :sent, :rolled_back))

  defp report_abandoned_outcome(parent, %Result{status: :failure}, started, options) do
    if not Process.alive?(parent) do
      report_outcome_failure(Keyword.get(options, :telemetry_context), started)
    end
  end

  defp report_abandoned_outcome(_parent, _result, _started, _options), do: :ok

  defp report_outcome_failure({resource, action}, started) do
    AshOnetime.Telemetry.external_recovery(
      System.monotonic_time() - started,
      :idempotency,
      resource,
      action,
      :outcome_unrecorded
    )
  end

  defp report_outcome_failure(nil, _started), do: :ok

  @impl AshOnetime.Store
  def lock_for_effect(%Target{} = target, %Claim{strategy: :idempotency} = claim, options)
      when is_list(options) do
    case validate_claim_lock_timeout(Keyword.get(options, :lock_timeout_ms)) do
      :ok ->
        with_checkout(target, fn -> lock_claim_for_effect(target, claim, options) end, options)

      {:error, %Result{} = result} ->
        result
    end
  end

  def lock_for_effect(_target, _claim, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp lock_claim_for_effect(target, claim, options) do
    with :ok <- transaction_preconditions(target),
         {:ok, locked} <-
           select_claim_under_timeout(
             target,
             claim,
             claim.id,
             Keyword.get(options, :lock_timeout_ms)
           ) do
      if Keyword.get(options, :recovery?, false) do
        resolve_recovery_lock(target, locked, claim)
      else
        resolve_locked_claim(target, locked, claim)
      end
    else
      {:error, %Result{} = result} ->
        result

      {:error, :missing} ->
        reason =
          if Keyword.get(options, :recovery?), do: :claim_not_found, else: :store_invariant

        Result.failure(reason, :sent, :open)
    end
  end

  # Bound only the claim-lock wait, not callbacks or the action body.
  # Capture lock_timeout, arm it, acquire the lock, then restore the prior value.
  # External completion bounds each write separately (ADR 0011).
  # A lock timeout aborts the transaction, so no restoration is possible there.
  defp select_claim_under_timeout(target, claim, claim_id, nil),
    do:
      select_claim(
        target,
        claim.strategy,
        logical_key(claim),
        claim_id,
        caller_lock_mode(claim_id)
      )

  # rule:claim-load-payload-timeout-restore
  defp select_claim_under_timeout(target, claim, claim_id, lock_timeout_ms) do
    with {:ok, previous} <- current_lock_timeout(target),
         :ok <- arm_claim_lock_timeout(target, lock_timeout_ms) do
      case select_claim(
             target,
             claim.strategy,
             logical_key(claim),
             claim_id,
             caller_lock_mode(claim_id)
           ) do
        {:error, %Result{reason: :lock_timeout}} = result ->
          result

        result ->
          # rule:claim-load-timeout-restore
          restore_lock_timeout(target, previous)
          result
      end
    else
      {:error, %Result{}} = error -> error
    end
  end

  defp current_lock_timeout(target) do
    case dispatched_query(target, "SHOW lock_timeout", []) do
      {:ok, %{rows: [[value]]}} when is_binary(value) -> {:ok, value}
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp restore_lock_timeout(target, previous) do
    _ = dispatched_query(target, "SET LOCAL lock_timeout = '#{previous}'", [])
    :ok
  end

  # rule:lock-l3
  defp caller_lock_mode(claim_id) when not is_nil(claim_id), do: "NO KEY UPDATE"
  # rule:lock-l4
  defp caller_lock_mode(nil), do: "NO KEY UPDATE"

  defp resolve_recovery_lock(target, locked, authorized) do
    # rule:recovery-lock-binding
    if same_recovery_binding?(locked, authorized) do
      case locked do
        %Claim{state: :complete} -> recovery_completion(target, locked)
        _processing -> resolve_locked_claim(target, locked, authorized)
      end
    else
      Result.failure(:claim_not_found, :sent, :open)
    end
  end

  defp recovery_completion(target, %Claim{hold_reference: reference} = claim)
       when not is_nil(reference),
       do: collision_result(target, claim)

  defp recovery_completion(target, claim) do
    case dispatched_query(target, "SELECT $1::timestamptz <= statement_timestamp()", [
           claim.response_retain_until
         ]) do
      # rule:recovery-response-expiry
      {:ok, %{rows: [[true]]}} -> Result.success(:complete_expired, claim: claim)
      {:ok, %{rows: [[false]]}} -> collision_result(target, claim)
      {:error, %Result{} = result} -> result
    end
  end

  defp same_recovery_binding?(
         %Claim{id: id, recovery_binding: %Binding{digest: digest} = locked},
         %Claim{id: id, recovery_binding: %Binding{digest: digest} = authorized}
       ),
       do: locked == authorized

  defp same_recovery_binding?(_locked, _authorized), do: false

  defp resolve_locked_claim(target, locked, granted) do
    cond do
      # rule:classify-complete-replay
      locked.state == :complete ->
        collision_result(target, locked)

      # rule:classify-attempt
      not locked.effect_local and locked.effect_attempt == granted.effect_attempt ->
        collision_result(target, copy_retention(locked, granted))

      # rule:classify-locked-stale-attempt
      true ->
        Result.failure(:request_in_progress, :sent, :open)
    end
  end

  defp copy_retention(claim, source),
    do: %{
      claim
      | retention_seconds: source.retention_seconds,
        response_retention_seconds: source.response_retention_seconds
    }

  @impl AshOnetime.Store
  def complete(target, claim, codec, digest, encoded_response),
    do: complete(target, claim, codec, digest, encoded_response, nil)

  @impl AshOnetime.Store
  def complete(
        %Target{} = target,
        %Claim{strategy: :idempotency} = claim,
        codec,
        digest,
        encoded_response,
        hold_reference
      ) do
    complete_mode(target, claim, codec, digest, encoded_response, :database, hold_reference)
  end

  def complete(_target, _claim, _codec, _digest, _encoded_response, _hold_reference),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @impl AshOnetime.Store
  def complete_external(target, claim, codec, digest, encoded_response),
    do: complete_external(target, claim, codec, digest, encoded_response, nil)

  @impl AshOnetime.Store
  def complete_external(target, claim, codec, digest, encoded_response, hold_reference),
    do: complete_external(target, claim, codec, digest, encoded_response, hold_reference, [])

  @impl AshOnetime.Store
  def complete_external(
        %Target{} = target,
        %Claim{strategy: :idempotency} = claim,
        codec,
        digest,
        encoded_response,
        hold_reference,
        options
      )
      when is_list(options) do
    lock_timeout_ms = Keyword.get(options, :lock_timeout_ms, 2_000)

    callback = fn ->
      case transaction_preconditions(target) do
        :ok ->
          complete_transaction(
            target,
            claim,
            codec,
            digest,
            encoded_response,
            {:external, lock_timeout_ms},
            hold_reference
          )

        {:error, %Result{} = result} ->
          result
      end
    end

    with :ok <- validate_hold(hold_reference),
         :ok <- validate_claim_lock_timeout(lock_timeout_ms) do
      with_checkout(target, callback, options)
    else
      {:error, %Result{} = result} -> result
      {:error, _error} -> Result.failure(:invalid_request, :not_started, :open)
    end
  end

  def complete_external(
        _target,
        _claim,
        _codec,
        _digest,
        _encoded_response,
        _hold_reference,
        _options
      ),
      do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp complete_mode(target, claim, codec, digest, payload, mode, hold_reference) do
    callback = fn ->
      case transaction_preconditions(target) do
        :ok ->
          complete_transaction(target, claim, codec, digest, payload, mode, hold_reference)

        {:error, %Result{} = result} ->
          result
      end
    end

    case validate_hold(hold_reference) do
      :ok -> with_checkout(target, callback)
      {:error, _error} -> Result.failure(:invalid_request, :not_started, :open)
    end
  end

  @doc false
  @spec release(Target.t(), binary()) :: {:ok, non_neg_integer()} | Result.t()
  def release(%Target{} = target, reference) do
    callback = fn ->
      case transaction_preconditions(target) do
        :ok -> release_query(target, reference)
        {:error, %Result{} = result} -> result
      end
    end

    case AshOnetime.Hold.validate_reference(reference) do
      :ok -> with_checkout(target, callback)
      {:error, _error} -> Result.failure(:invalid_request, :not_started, :open)
    end
  end

  def release(_target, _reference),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp release_query(target, reference) do
    sql = """
    UPDATE #{relation(target, "ash_onetime_idempotency_claims")}
    SET hold_reference = NULL,
        -- rule:M-dst-release
        retain_until = GREATEST(retain_until, statement_timestamp() + extract(epoch FROM (retain_until - admitted_at)) * interval '1 second')
    WHERE logical_partition = $1 AND hold_reference = $2
    """

    case dispatched_query(target, sql, [target.logical_partition, reference]) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, %Result{} = result} -> result
    end
  end

  defp validate_hold(nil), do: :ok
  defp validate_hold(reference), do: AshOnetime.Hold.validate_reference(reference)

  @impl AshOnetime.Store
  def load(%Target{} = target, %Claim{} = claim, options) when is_list(options) do
    callback = fn ->
      with :ok <- transaction_preconditions(target),
           {:ok, loaded} <-
             select_claim_under_timeout(
               target,
               claim,
               # rule:external-replay-lock-timeout
               nil,
               Keyword.get(options, :lock_timeout_ms)
             ),
           {:ok, result} <- loaded_result(target, copy_retention(loaded, claim)) do
        result
      else
        {:error, %Result{} = result} -> result
        {:error, :missing} -> Result.failure(:store_invariant, :sent, :open)
      end
    end

    case validate_claim_lock_timeout(Keyword.get(options, :lock_timeout_ms)) do
      :ok -> with_checkout(target, callback, options)
      {:error, %Result{} = result} -> result
    end
  end

  def load(_target, _claim, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  def recovery_claim(%Target{} = target, operation, tenant, id) do
    with_checkout(target, fn ->
      with :ok <- transaction_preconditions(target) do
        sql = """
        SELECT #{recovery_projection()}
        FROM #{relation(target, "ash_onetime_idempotency_claims")} claims
        #{outcome_join(target)}
        WHERE claims.logical_partition=$1 AND claims.operation_hash=$2
          AND claims.recovery_tenant=$3 AND claims.id=$4::uuid
          AND NOT claims.effect_local
        """

        select_claim_result(target, :idempotency, sql, [
          target.logical_partition,
          operation,
          tenant,
          dump_uuid(id)
        ])
      end
    end)
  end

  def pending_recovery(%Target{} = target, operation, tenant, cursor, limit) do
    with_checkout(target, fn ->
      with :ok <- transaction_preconditions(target),
           {:ok, after_key} <- recovery_cursor(target, operation, tenant, cursor) do
        select_pending_recovery(target, operation, tenant, after_key, limit)
      end
    end)
  end

  defp select_pending_recovery(target, operation, tenant, after_key, limit) do
    {after_clause, after_parameters} = pending_after(after_key)

    sql = """
    SELECT #{recovery_projection("NULL::text")}
    FROM #{relation(target, "ash_onetime_idempotency_claims")} claims
    WHERE claims.logical_partition=$1 AND claims.operation_hash=$2
      -- rule:recovery-pending-tenant
      AND claims.recovery_tenant=$3
      AND pg_catalog.sha256(claims.recovery_tenant)=pg_catalog.sha256($3)
      AND NOT claims.effect_local
      AND claims.state='processing' AND #{@owned_recovery_context}#{after_clause}
    ORDER BY claims.admitted_at, claims.id
    LIMIT $4
    """

    parameters = [target.logical_partition, operation, tenant, limit] ++ after_parameters

    with {:ok, %{rows: rows}} <- dispatched_query(target, sql, parameters) do
      {:ok, Enum.map(rows, &decode_selected_claim(:idempotency, &1))}
    end
  end

  defp pending_after(nil), do: {"", []}

  defp pending_after({time, id}),
    do: {" AND (claims.admitted_at, claims.id) > ($5::timestamptz, $6::uuid)", [time, id]}

  defp recovery_cursor(_target, _operation, _tenant, nil), do: {:ok, nil}

  defp recovery_cursor(target, operation, tenant, digest) do
    sql = """
    SELECT admitted_at,id
    FROM #{relation(target, "ash_onetime_idempotency_claims")}
    WHERE logical_partition=$1 AND operation_hash=$2 AND recovery_tenant=$3
      AND recovery_binding_digest=$4 AND NOT effect_local
      -- rule:recovery-unowned-cursor
      AND #{@owned_recovery_context}
    -- rule:recovery-cursor-limit
    LIMIT 2
    """

    case dispatched_query(target, sql, [target.logical_partition, operation, tenant, digest]) do
      {:ok, %{rows: [[time, id]]}} -> {:ok, {time, id}}
      {:ok, _rows} -> {:error, Result.failure(:invalid_request, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp recovery_projection(outcome \\ "outcome.outcome") do
    Enum.map_join(@idempotency_columns, ", ", &("claims." <> &1)) <>
      ", NULL::bytea, " <> outcome
  end

  # Read committed completion in a separate transaction. The exact complete row
  # returns `:complete`. A missing row or a different attempt returns `:absent`.
  @spec committed_completion(Target.t(), Claim.t()) :: :complete | :absent | Result.t()
  def committed_completion(%Target{} = target, %Claim{strategy: :idempotency, id: id} = claim)
      when is_binary(id) do
    target = %{target | query_timeout: nil}

    with_checkout(target, fn -> read_committed_completion(target, claim) end)
  end

  def committed_completion(_target, _claim),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp read_committed_completion(target, claim) do
    if target.repo_module.in_transaction?() do
      Result.failure(:in_transaction, :not_started, :open)
    else
      with_read_transaction(target, fn -> select_committed_state(target, claim) end)
    end
  end

  defp select_committed_state(target, claim) do
    {logical_partition, operation_hash, scope_hash, key_hash} = logical_key(claim)

    # rule:delivery-committed-generation
    sql = """
    SELECT state
    FROM #{relation(target, "ash_onetime_idempotency_claims")}
    WHERE #{@logical_key_predicate} AND id = $5::uuid
      -- rule:delivery-completion-attempt
      AND effect_attempt = $6::bigint
    """

    # -- end-rule:delivery-committed-generation

    case dispatched_query(
           target,
           sql,
           [
             logical_partition,
             operation_hash,
             scope_hash,
             key_hash,
             dump_uuid(claim.id),
             claim.effect_attempt
           ]
         ) do
      {:ok, %{num_rows: 1, rows: [["complete"]]}} -> :complete
      {:ok, %{num_rows: count}} when count in [0, 1] -> :absent
      {:ok, _result} -> Result.failure(:store_invariant, :sent, :not_applicable)
      {:error, %Result{} = result} -> result
    end
  end

  @max_partition_drops 128

  @spec cleanup(Target.t(), pos_integer(), pos_integer()) ::
          {:ok, AshOnetime.Store.cleanup_counts()} | Result.t()
  def cleanup(%Target{} = target, batch_size, partition_limit)
      # rule:cleanup-partition-limit-guard
      when is_integer(batch_size) and batch_size > 0 and batch_size <= 10_000 and
             is_integer(partition_limit) and partition_limit >= 1 and
             partition_limit <= @max_partition_drops do
    with {:ok, deadline} <- Deadline.new([]),
         {:ok, counts, %{}} <-
           direct_maintenance_step(target, :cleanup, %{batch_size: batch_size}, deadline),
         {:ok, prune, refused} <-
           direct_maintenance_step(target, :prune, %{partition_limit: partition_limit}, deadline) do
      if Map.keys(refused) -- [:lock_unavailable] == [] do
        {:ok, counts |> Map.merge(prune) |> Map.put(:payload_partitions_refused, refused)}
      else
        Result.failure(:prune_blocked, :sent, :committed)
      end
    else
      %Result{} = result -> result
      {:error, error} -> Result.failure(error.code, :not_started, :not_applicable)
    end
  end

  def cleanup(_target, _batch_size, _partition_limit),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @abandonment_floor_seconds 86_400
  @abandonment_ceiling_seconds 315_576_000_000

  @spec reap(Target.t(), pos_integer(), pos_integer()) ::
          {:ok, non_neg_integer()} | Result.t()
  def reap(%Target{} = target, batch_size, abandonment_seconds)
      when is_integer(batch_size) and batch_size > 0 and batch_size <= 10_000 and
             is_integer(abandonment_seconds) and abandonment_seconds >= @abandonment_floor_seconds and
             abandonment_seconds <= @abandonment_ceiling_seconds do
    settings = %{batch_size: batch_size, reap_after: abandonment_seconds}

    with {:ok, deadline} <- Deadline.new([]),
         {:ok, %{reaped: count}, %{}} <-
           direct_maintenance_step(target, :reap, settings, deadline) do
      {:ok, count}
    else
      %Result{} = result -> result
      {:error, error} -> Result.failure(error.code, :not_started, :not_applicable)
    end
  end

  def reap(_target, _batch_size, _abandonment_seconds),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @max_months_ahead 24

  @spec roll_partitions(Target.t(), pos_integer()) ::
          {:ok, %{partitions_created: non_neg_integer()}} | Result.t()
  def roll_partitions(%Target{} = target, months_ahead)
      when is_integer(months_ahead) and months_ahead >= 1 and months_ahead <= @max_months_ahead do
    with {:ok, deadline} <- Deadline.new([]),
         {:ok, counts, %{}} <-
           direct_maintenance_step(target, :roll, %{months_ahead: months_ahead}, deadline) do
      {:ok, counts}
    else
      %Result{} = result -> result
      {:error, error} -> Result.failure(error.code, :not_started, :not_applicable)
    end
  end

  def roll_partitions(_target, _months_ahead),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @spec held_backlog(Target.t(), keyword()) :: {:ok, AshOnetime.Store.held_backlog()} | Result.t()
  def held_backlog(target, options \\ [])

  def held_backlog(%Target{} = target, options) do
    case Deadline.new(options) do
      {:ok, deadline} -> maintenance_read(target, deadline, &held_backlog_query(target, &1))
      {:error, error} -> Result.failure(error.code, :not_started, :not_applicable)
    end
  end

  def held_backlog(_target, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  @doc false
  def held_backlog_query(target, query) do
    sql = """
    SELECT pg_catalog.count(*),
           EXTRACT(EPOCH FROM (statement_timestamp() - pg_catalog.min(admitted_at)))::bigint
    FROM #{relation(target, "ash_onetime_idempotency_claims")}
    WHERE hold_reference IS NOT NULL
    """

    backlog_result(query.(sql, []), :held_count)
  end

  @spec processing_backlog(Target.t(), keyword()) ::
          {:ok, AshOnetime.Store.processing_backlog()} | Result.t()
  def processing_backlog(target, options \\ [])

  def processing_backlog(%Target{} = target, options) do
    sql = """
    SELECT pg_catalog.count(*),
           EXTRACT(EPOCH FROM (statement_timestamp() - pg_catalog.min(inserted_at)))::bigint
    FROM #{relation(target, "ash_onetime_idempotency_claims")}
    WHERE state = 'processing'
    """

    backlog(target, sql, :processing_count, options)
  end

  def processing_backlog(_target, _options),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp backlog(target, sql, count_key, options) do
    case Deadline.new(options) do
      {:ok, deadline} ->
        maintenance_read(target, deadline, &backlog_result(&1.(sql, []), count_key))

      {:error, error} ->
        Result.failure(error.code, :not_started, :not_applicable)
    end
  end

  defp backlog_result({:ok, %{rows: [[count, age]]}}, count_key)
       when is_integer(count) and count >= 0,
       do: {:ok, %{count_key => count, oldest_age_seconds: oldest_age(count, age)}}

  defp backlog_result({:ok, _}, _count_key),
    do: {:error, Result.failure(:store_invariant, :sent, :rolled_back)}

  defp backlog_result({:error, _} = error, _count_key), do: error

  @spec nonce_retention_deadline(Target.t(), binary(), binary(), binary()) ::
          {:ok, DateTime.t()} | :not_found | Result.t()
  def nonce_retention_deadline(%Target{} = target, operation_hash, scope_hash, key_hash)
      when is_binary(operation_hash) and byte_size(operation_hash) == 32 and
             is_binary(scope_hash) and byte_size(scope_hash) == 32 and
             is_binary(key_hash) and byte_size(key_hash) == 32 do
    parameters = [target.logical_partition, operation_hash, scope_hash, key_hash]
    with_checkout(target, fn -> nonce_retention_deadline_query(target, parameters) end)
  rescue
    _exception -> Result.failure(:checkout_unavailable, :not_started, :not_applicable)
  catch
    :exit, _reason -> Result.failure(:checkout_unavailable, :not_started, :not_applicable)
  end

  def nonce_retention_deadline(_target, _operation_hash, _scope_hash, _key_hash),
    do: Result.failure(:invalid_request, :not_started, :not_applicable)

  defp nonce_retention_deadline_query(target, parameters) do
    sql = """
    SELECT retain_until FROM #{relation(target, "ash_onetime_nonce_claims")}
    WHERE #{@logical_key_predicate}
    """

    case nonce_deadline_query(target, sql, parameters) do
      {:ok, %{rows: [[%DateTime{} = deadline]]}} -> {:ok, deadline}
      {:ok, %{rows: []}} -> :not_found
      # rule:nonce-retention-read-dispatch
      {:ok, _result} -> Result.failure(:store_invariant, :not_started, :not_applicable)
      {:error, %Result{} = result} -> result
    end
  end

  # The sole caller supplies the nonce deadline statement with a quoted table and bound values.
  # sobelow_skip ["SQL.Query"]
  defp nonce_deadline_query(target, sql, parameters) do
    # A failed observation must not abort the host's earlier writes. Postgrex
    # savepoint mode requires an existing transaction; outside one use a normal read.
    # rule:nonce-retention-read-savepoint
    mode = if target.repo_module.in_transaction?(), do: :savepoint, else: :transaction

    query = fn -> store_query(target, sql, parameters, mode: mode) end

    case with_read_transaction(target, query) do
      {:ok, result} ->
        {:ok, result}

      {:error, error} ->
        result = classify_query_error(error)
        {:error, %{result | admission_dispatch: :not_started, transaction: :not_applicable}}
    end
  end

  defp oldest_age(0, _age), do: nil
  defp oldest_age(_count, age) when is_integer(age), do: max(age, 0)
  defp oldest_age(_count, _age), do: 0

  defp claim_attempt(target, %Request{strategy: :one_time_nonce} = request, attempt) do
    with {:ok, aggregate} <- validate_nonce(request),
         result <- insert_claim(target, request, aggregate) do
      resolve_insert(target, request, result, attempt)
    else
      {:error, :invalid_nonce_window} ->
        # rule:nonce-retention-replay
        expired_nonce_result(target, request)
    end
  end

  defp claim_attempt(
         target,
         %Request{strategy: :idempotency, recovery_binding: :invalid, effect_local: false} =
           request,
         _attempt
       ) do
    case select_claim(target, request.strategy, logical_key(target, request)) do
      {:ok, %Claim{recovery_binding: nil} = legacy} ->
        collision_result(target, legacy)

      {:error, %Result{} = failure} ->
        failure

      _missing_or_bound ->
        Result.failure(:recovery_context_invalid, :sent, :open)
    end
  end

  defp claim_attempt(target, %Request{strategy: :idempotency} = request, attempt) do
    resolve_insert(target, request, insert_claim(target, request, nil), attempt)
  end

  # No admission pre-read: valid proofs still use INSERT/ON CONFLICT. An invalid
  # window can only reject. Preserve legacy errors when retain_for was omitted.
  defp expired_nonce_result(target, %Request{retain_for: retain_for} = request)
       when is_integer(retain_for) do
    case select_nonce_for_replay(target, request) do
      {:ok, claim} ->
        # rule:nonce-retention-stored-deadline
        if DateTime.compare(request.clock.now(), claim.retain_until) in [:lt, :eq] do
          collision_result(target, claim)
        else
          Result.failure(:invalid_nonce_window, :sent, :open)
        end

      {:error, :missing} ->
        Result.failure(:invalid_nonce_window, :sent, :open)

      {:error, %Result{} = result} ->
        result
    end
  end

  defp expired_nonce_result(_target, _request),
    do: Result.failure(:invalid_nonce_window, :not_started, :open)

  defp select_nonce_for_replay(target, request) do
    {table, columns} = claim_projection(:one_time_nonce)

    # This lookup only chooses a refusal; it can never admit or mutate a claim.
    # A plain SELECT observes the committed deadline without blocking on row locks.
    # Cleanup racing this observation is safe: both possible results refuse admission.
    sql = """
    SELECT #{columns}
    FROM #{relation(target, table)}
    WHERE #{@logical_key_predicate}
    """

    # rule:nonce-retention-read-lock
    case dispatched_query(target, sql, Tuple.to_list(logical_key(target, request))) do
      {:ok, %{num_rows: 1, rows: [row]}} -> {:ok, decode_claim(:one_time_nonce, row)}
      {:ok, %{num_rows: 0}} -> {:error, :missing}
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp complete_transaction(target, claim, codec, digest, encoded_response, mode, hold_reference) do
    with :ok <- validate_completion(codec, digest, encoded_response),
         {:ok, partition_date} <- database_date(target, completion_mode(mode)),
         :ok <-
           completion_statement(target, mode, fn ->
             insert_payload(target, partition_date, claim.id, encoded_response)
           end),
         {:ok, completed} <-
           completion_statement(target, mode, fn ->
             update_complete(
               target,
               claim,
               partition_date,
               codec,
               digest,
               completion_mode(mode),
               hold_reference
             )
           end) do
      # rule:pc_complete_codec_nil
      # rule:pc_complete_digest_nil
      # rule:pc_complete_payload_nil
      Result.success(:complete, claim: completed, payload: encoded_response)
    else
      # -- end-rule:pc_complete_codec_nil
      # -- end-rule:pc_complete_digest_nil
      # -- end-rule:pc_complete_payload_nil
      {:error, %Result{reason: :lock_timeout}} when is_tuple(mode) ->
        target.repo_module.rollback(
          AshOnetime.Error.new(
            :request_in_progress,
            "a request for this key is already processing"
          )
        )

      {:error, %Result{} = result} ->
        rollback_completion(target, result)

      {:error, reason} ->
        rollback_completion(target, Result.failure(reason, :not_started, :rolled_back))
    end
  end

  defp completion_mode({:external, _timeout}), do: :external
  defp completion_mode(mode), do: mode

  defp completion_statement(_target, :database, statement), do: statement.()

  # rule:M-complete
  defp completion_statement(target, {:external, lock_timeout_ms}, statement) do
    with {:ok, previous_timeout} <- current_lock_timeout(target),
         :ok <- arm_claim_lock_timeout(target, lock_timeout_ms) do
      # rule:M-complete-restore
      case statement.() do
        {:error, %Result{transaction: transaction}} = error
        when transaction in [:rolled_back, :unknown] ->
          error

        result ->
          restore_lock_timeout(target, previous_timeout)
          result
      end
    end
  end

  defp resolve_insert(_target, request, {:ok, %Claim{} = claim}, _attempt),
    do: Result.success(:admitted, claim: copy_retention(claim, request))

  defp resolve_insert(target, request, :conflict, attempt) do
    case select_claim(target, request.strategy, logical_key(target, request)) do
      {:ok, claim} ->
        collision_result(target, claim)

      {:error, :missing} when attempt == 0 ->
        claim_attempt(target, request, 1)

      {:error, :missing} ->
        Result.failure(:store_invariant, :sent, :open)

      {:error, %Result{} = result} ->
        result
    end
  end

  defp resolve_insert(_target, _request, {:error, %Result{} = result}, _attempt), do: result

  defp resolve_insert(target, request, :swept, _attempt), do: swept_nonce_result(target, request)

  # Cleanup may already have removed the claim of a proof whose cleanup deadline is at or before
  # the bound. A claim that remains still classifies the replay as a collision.
  # rule:nonce-swept-refusal
  defp swept_nonce_result(target, request) do
    case select_nonce_for_replay(target, request) do
      {:ok, swept_claim} -> collision_result(target, swept_claim)
      {:error, :missing} -> Result.failure(:invalid_nonce_window, :sent, :open)
      {:error, %Result{} = result} -> result
    end
  end

  # rule:collision-nonce
  defp collision_result(_target, %Claim{strategy: :one_time_nonce} = claim),
    do: Result.success(:collision, claim: claim)

  defp collision_result(target, %Claim{} = claim) do
    # rule:collision-loaded-success
    case loaded_result(target, claim) do
      {:ok, %Result{} = result} -> result
      # rule:collision-loaded-failure
      {:error, %Result{} = failure} -> failure
    end
  end

  # rule:loaded-processing
  defp loaded_result(_target, %Claim{strategy: :idempotency, state: :processing} = claim) do
    {:ok, Result.success(:processing, claim: claim)}
  end

  # rule:loaded-expired
  defp loaded_result(
         _target,
         %Claim{strategy: :idempotency, state: :complete, response_expired_at: %DateTime{}} =
           claim
       ) do
    {:ok, Result.success(:complete_expired, claim: claim)}
  end

  # rule:loaded-complete
  defp loaded_result(_target, %Claim{strategy: :idempotency, state: :complete} = claim) do
    payload = claim.response_payload

    if is_binary(payload) and byte_size(payload) <= @payload_ceiling and
         fixed_digest_equal?(:crypto.hash(:sha256, payload), claim.response_digest) do
      {:ok, Result.success(:complete, claim: claim, payload: payload)}
      # rule:loaded-corrupt
    else
      {:error, Result.failure(:corrupt_payload, :sent, :open)}
    end
  end

  # rule:loaded-nonce
  defp loaded_result(_target, %Claim{strategy: :one_time_nonce} = claim) do
    {:ok, Result.success(:collision, claim: claim)}
  end

  # rule:loaded-invalid
  defp loaded_result(_target, _claim) do
    {:error, Result.failure(:store_invariant, :sent, :open)}
  end

  defp insert_claim(target, %Request{strategy: :idempotency} = request, _cleanup_after) do
    sql = """
    INSERT INTO #{relation(target, "ash_onetime_idempotency_claims")}
      (id, logical_partition, operation_hash, scope_hash, key_hash, fingerprint, state,
       admitted_at, retain_until, inserted_at, effect_local, effect_attempt, response_retain_until,
       recovery_context, recovery_tenant, recovery_codec, recovery_response_digest, recovery_binding_digest)
    VALUES ($1::uuid, $2, $3, $4, $5, $6, 'processing',
            transaction_timestamp(),
            transaction_timestamp() + ($7::bigint * interval '1 second'),
            transaction_timestamp(), $8, $9,
            transaction_timestamp() + ($10::bigint * interval '1 second'), $11, $12, $13, $14, $15)
    ON CONFLICT DO NOTHING
    RETURNING #{Enum.join(@idempotency_columns, ", ")}
    """

    query_claim(
      target,
      sql,
      [
        dump_uuid(request.id),
        target.logical_partition,
        request.operation_hash,
        request.scope_hash,
        request.key_hash,
        # rule:r_iso_o4
        request.fingerprint,
        request.retention_seconds,
        request.effect_local,
        if(request.effect_local, do: 0, else: 1),
        # -- end-rule:r_iso_o4
        request.response_retention_seconds || request.retention_seconds
      ] ++ Binding.columns(request.recovery_binding),
      :idempotency
    )
  end

  defp insert_claim(
         target,
         %Request{strategy: :one_time_nonce} = request,
         aggregate
       ) do
    # Compare the proof's acceptance deadline ($10), not the stored retention: the stored value
    # follows the database clock and the presented retain_for, so neither survives a replay.
    sql = """
    WITH bound AS (
      SELECT cutoff FROM #{relation(target, "ash_onetime_nonce_cleanup_bound")}
    ), inserted AS (
      INSERT INTO #{relation(target, "ash_onetime_nonce_claims")}
        (id, logical_partition, operation_hash, scope_hash, key_hash, issued_at, expires_at, verifier_id,
         admitted_at, retain_until, inserted_at)
      SELECT $1::uuid, $2::text, $3::bytea, $4::bytea, $5::bytea, $6::timestamptz, $7::timestamptz, $8::text,
             transaction_timestamp(),
             GREATEST(
               $9::timestamptz,
               transaction_timestamp() + (#{AshOnetime.Window.cleanup_skew_margin_seconds()} * interval '1 second')
             ),
             transaction_timestamp()
      FROM bound
      -- rule:nonce-admission-swept-bound
      WHERE $10::timestamptz > bound.cutoff
      ON CONFLICT DO NOTHING
      RETURNING id, logical_partition, operation_hash, scope_hash, key_hash, issued_at, expires_at, verifier_id,
                admitted_at, retain_until, inserted_at
    )
    SELECT
      -- rule:nonce-admission-swept-classification
      $10::timestamptz > bound.cutoff,
      inserted.*
    FROM bound LEFT JOIN inserted ON true
    """

    parameters = [
      dump_uuid(request.id),
      target.logical_partition,
      request.operation_hash,
      request.scope_hash,
      request.key_hash,
      aggregate.issued_at,
      aggregate.expires_at,
      aggregate.verifier_id,
      aggregate.cleanup_after,
      aggregate.swept_after
    ]

    with :ok <- share_cleanup_bound(target) do
      nonce_insert_result(dispatched_query(target, sql, parameters))
    end
  end

  # Cleanup raises the bound under the same key, held exclusively until it commits its deletes.
  # Holding the key shared before the insert statement starts means that statement's snapshot
  # already sees every committed raise; a deletion still in flight cannot be waited out unseen.
  defp share_cleanup_bound(target) do
    sql = """
    SELECT
      -- rule:nonce-admission-bound-lock
      pg_catalog.pg_advisory_xact_lock_shared(#{@nonce_bound_lock_class}, bound.tableoid::integer)
    FROM #{relation(target, "ash_onetime_nonce_cleanup_bound")} AS bound
    """

    case dispatched_query(target, sql, []) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp nonce_insert_result({:ok, %{num_rows: 1, rows: [[true, nil | _absent]]}}), do: :conflict

  defp nonce_insert_result({:ok, %{num_rows: 1, rows: [[true | row]]}}),
    do: {:ok, decode_claim(:one_time_nonce, row)}

  defp nonce_insert_result({:ok, %{num_rows: 1, rows: [[false | _absent]]}}), do: :swept

  defp nonce_insert_result({:ok, _result}),
    do: {:error, Result.failure(:store_invariant, :sent, :open)}

  defp nonce_insert_result({:error, %Result{} = result}), do: {:error, result}

  defp query_claim(target, sql, parameters, strategy) do
    case dispatched_query(target, sql, parameters) do
      {:ok, %{num_rows: 1, rows: [row]}} -> {:ok, decode_claim(strategy, row)}
      {:ok, %{num_rows: 0, rows: []}} -> :conflict
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp select_claim(target, strategy, logical_key_element, claim_id \\ nil, lock_mode \\ "UPDATE")

  defp select_claim(
         target,
         strategy,
         {logical_partition, operation_hash, scope_hash, key_hash},
         claim_id,
         lock_mode
       ) do
    {table, columns} = claim_projection(strategy)
    columns = columns |> String.split(", ") |> Enum.map_join(", ", &("claims." <> &1))

    {joins, extra} =
      if strategy == :idempotency do
        # rule:partition-pruning-predicate
        {"LEFT JOIN #{relation(target, "ash_onetime_response_payloads")} payload ON payload.logical_partition=claims.logical_partition AND payload.partition_date=claims.response_partition AND payload.claim_id=claims.id " <>
           outcome_join(target), ", payload.encoded_response, outcome.outcome"}
      else
        {"", ""}
      end

    # rule:effect-lock-generation
    id_predicate = if claim_id, do: " AND claims.id=$5::uuid", else: ""

    parameters =
      [logical_partition, operation_hash, scope_hash, key_hash] ++
        if(claim_id, do: [dump_uuid(claim_id)], else: [])

    sql = """
    SELECT #{columns}#{extra}
    FROM #{relation(target, table)} claims #{joins}
    WHERE claims.logical_partition=$1 AND claims.operation_hash=$2 AND claims.scope_hash=$3 AND claims.key_hash=$4#{id_predicate}
    """

    # rule:load-after-claim-lock
    if strategy == :idempotency do
      lock_sql = """
      SELECT 1 FROM #{relation(target, table)} claims
      WHERE claims.logical_partition=$1 AND claims.operation_hash=$2 AND claims.scope_hash=$3 AND claims.key_hash=$4#{id_predicate}
      FOR #{lock_mode} OF claims
      """

      case dispatched_query(target, lock_sql, parameters) do
        {:ok, %{num_rows: 1}} -> select_claim_result(target, strategy, sql, parameters)
        {:ok, %{num_rows: 0}} -> {:error, :missing}
        {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
        {:error, %Result{} = result} -> {:error, result}
      end
    else
      # rule:nonce-select-lock
      select_claim_result(target, strategy, sql <> " FOR #{lock_mode} OF claims", parameters)
    end

    # -- end-rule:load-after-claim-lock
  end

  defp outcome_join(target) do
    """
    LEFT JOIN #{relation(target, "ash_onetime_effect_outcomes")} outcome
      ON outcome.claim_id=claims.id AND outcome.attempt=claims.effect_attempt
      AND (to_jsonb(outcome)->>'operation_hash' IS NULL OR
           (to_jsonb(outcome)->>'operation_hash')::bytea=claims.operation_hash)
      AND (to_jsonb(outcome)->>'logical_partition' IS NULL OR
           to_jsonb(outcome)->>'logical_partition'=claims.logical_partition)
    """
  end

  defp select_claim_result(target, strategy, sql, parameters) do
    case dispatched_query(target, sql, parameters) do
      {:ok, %{num_rows: 1, rows: [row]}} -> {:ok, decode_selected_claim(strategy, row)}
      {:ok, %{num_rows: 0}} -> {:error, :missing}
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp decode_selected_claim(:idempotency, row) do
    {columns, [payload, outcome]} = Enum.split(row, length(@idempotency_columns))
    claim = decode_claim(:idempotency, columns)
    %{claim | response_payload: payload, effect_state: effect_state(claim, outcome)}
  end

  defp decode_selected_claim(strategy, row), do: decode_claim(strategy, row)

  defp claim_projection(:idempotency),
    do: {"ash_onetime_idempotency_claims", Enum.join(@idempotency_columns, ", ")}

  defp claim_projection(:one_time_nonce) do
    {"ash_onetime_nonce_claims",
     "id, logical_partition, operation_hash, scope_hash, key_hash, issued_at, expires_at, verifier_id, " <>
       "admitted_at, retain_until, inserted_at"}
  end

  defp insert_payload(target, partition_date, id, encoded_response) do
    sql = """
    INSERT INTO #{relation(target, "ash_onetime_response_payloads")}
      (logical_partition, partition_date, claim_id, encoded_response)
    VALUES ($1, $2, $3::uuid, $4)
    ON CONFLICT DO NOTHING
    RETURNING claim_id
    """

    case dispatched_query(target, sql, [
           target.logical_partition,
           partition_date,
           dump_uuid(id),
           # rule:r26
           encoded_response
         ]) do
      {:ok, %{num_rows: 1}} -> :ok
      # -- end-rule:r26
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp update_complete(target, claim, partition_date, codec, digest, mode, hold_reference) do
    retention_update =
      case mode do
        :database ->
          ""

        :external ->
          # rule:pc_o4_completion_deadline_expression
          # rule:M-dst-complete
          ", retain_until = statement_timestamp() + COALESCE($10::bigint, extract(epoch FROM (retain_until - admitted_at))) * interval '1 second', response_retain_until = statement_timestamp() + COALESCE($11::bigint, $10::bigint, extract(epoch FROM (response_retain_until - admitted_at))) * interval '1 second'"
          # -- end-rule:pc_o4_completion_deadline_expression
      end

    retention_update =
      if mode == :database,
        do:
          ", response_retain_until = admitted_at + COALESCE($11::bigint, extract(epoch FROM (response_retain_until - admitted_at))) * interval '1 second'",
        else: retention_update

    # rule:completion-attempt-bind
    attempt_bind =
      if mode == :external,
        do: " AND effect_attempt = $12::bigint",
        else: " AND $12::bigint IS NOT DISTINCT FROM $12::bigint"

    sql = """
    UPDATE #{relation(target, "ash_onetime_idempotency_claims")}
    SET state = 'complete', response_partition = $1, response_codec = $2,
        response_digest = $3, hold_reference = $9#{retention_update}
    WHERE #{@completion_key_predicate}
      -- rule:completion-once
      AND id = $8::uuid AND state = 'processing'#{attempt_bind}
      AND $10::bigint IS NOT DISTINCT FROM $10::bigint
      AND EXISTS (
        SELECT 1
        FROM #{relation(target, "ash_onetime_response_payloads")}
        WHERE logical_partition = $4 AND claim_id = $8::uuid AND partition_date = $1
      )
    RETURNING #{Enum.join(@idempotency_columns, ", ")}
    """

    # rule:pc_o4_date_copy
    parameters =
      [partition_date, codec, digest] ++
        Tuple.to_list(logical_key(claim)) ++
        [
          dump_uuid(claim.id),
          # rule:r25
          hold_reference,
          claim.retention_seconds,
          claim.response_retention_seconds,
          # rule:r13
          # -- end-rule:r25
          claim.effect_attempt
        ]

    case dispatched_query(target, sql, parameters) do
      {:ok, %{num_rows: 1, rows: [row]}} -> {:ok, decode_claim(:idempotency, row)}
      # -- end-rule:r13
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end

    # -- end-rule:pc_o4_date_copy
  end

  defp database_date(target, mode) do
    timestamp = if mode == :external, do: "statement_timestamp()", else: "transaction_timestamp()"

    # rule:completion-partition-clock
    case dispatched_query(target, "SELECT (#{timestamp} AT TIME ZONE 'UTC')::date", []) do
      {:ok, %{rows: [[%Date{} = date]]}} -> {:ok, date}
      {:ok, _result} -> {:error, Result.failure(:store_invariant, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp committed_claim_transaction(target, request, lock_timeout_ms) do
    target = %{target | query_timeout: nil}

    with_dynamic_repo(target, fn ->
      with_worker_deadline(target, fn ->
        run_committed_claim_transaction(target, request, lock_timeout_ms)
      end)
    end)
  rescue
    exception ->
      # Surface the original exception class via telemetry before collapsing to
      # :dispatched_unknown. The lib's posture is telemetry-only (a fresh application sees
      # nothing unless it attaches a handler); a Logger call would break that for consumers
      # with a default backend. The event carries the exception CLASS only (not the struct)
      # to avoid leaking request material that may be embedded in an exception message.
      AshOnetime.Telemetry.uncertain_exception(request.strategy,
        phase: :committed_claim,
        exception: exception.__struct__
      )

      Result.failure(:dispatched_unknown, :unknown, :unknown)
  catch
    :exit, _reason -> Result.failure(:disconnected, :unknown, :unknown)
    _kind, _reason -> Result.failure(:dispatched_unknown, :unknown, :unknown)
  end

  defp run_committed_claim_transaction(target, request, lock_timeout_ms) do
    if target.repo_module.in_transaction?() do
      Result.failure(:store_invariant, :not_started, :not_applicable)
    else
      # The worker's own deadline governs its transaction, not the host repo's :timeout (Ecto
      # defaults to 15 seconds, below the 25-second lock-wait cap). The caller kills the worker
      # at @committed_claim_timeout; the extra margin keeps DBConnection from firing first.
      target.repo_module.transaction(
        fn -> claim_for_commit(target, request, lock_timeout_ms) end,
        timeout: @worker_ecto_timeout
      )
      |> committed_transaction_result()
    end
  end

  defp claim_for_commit(target, request, lock_timeout_ms) do
    # Judge correction 1 (ADR-0010): the same-key retry blocks in THIS worker's
    # select_claim FOR UPDATE when the original caller holds the pre-peer claim lock —
    # a second connection this process owns, so only a transaction-scoped lock_timeout
    # armed here bounds the wait. Armed only when the external path passes it.
    case arm_claim_lock_timeout(target, lock_timeout_ms) do
      :ok -> resolve_claim_for_commit(target, request)
      {:error, %Result{} = result} -> target.repo_module.rollback(result)
    end
  end

  defp resolve_claim_for_commit(target, %Claim{} = authorized) do
    with :ok <- transaction_preconditions(target),
         {:ok, locked} <-
           select_claim(target, :idempotency, logical_key(authorized), authorized.id),
         true <- same_recovery_binding?(locked, authorized) do
      case locked do
        %Claim{state: :processing} -> increment_attempt(target, locked, authorized)
        %Claim{state: :complete} -> Result.success(:complete, claim: locked)
      end
    else
      {:error, %Result{} = failure} -> target.repo_module.rollback(failure)
      _missing -> target.repo_module.rollback(Result.failure(:claim_not_found, :sent, :open))
    end
  end

  defp resolve_claim_for_commit(target, %Request{} = request) do
    # `:collision` is nonce-only by construction (collision_result/2 returns it only for
    # :one_time_nonce; idempotency collisions resolve to :processing/:complete via loaded_result/2),
    # so admitting it here introduces no idempotency-path change. It lets a committed nonce
    # retry (a reused proof whose marker already committed independently) reach decide/5's
    # :collision arm instead of being rolled back to :store_invariant. See ADR-0003.
    case claim(target, request) do
      %Result{claim: %Claim{strategy: :idempotency, effect_local: false} = claim} = result ->
        keyed_grant(target, request, claim, result)

      %Result{status: :processing} ->
        target.repo_module.rollback(Result.failure(:request_in_progress, :sent, :open))

      %Result{status: status, transaction: :open} = result
      when status in [:admitted, :complete, :complete_expired, :collision] ->
        result

      %Result{} = result ->
        target.repo_module.rollback(result)
    end
  end

  defp keyed_grant(target, request, claim, result) do
    if claim.fingerprint == request.fingerprint do
      case Binding.keyed_match(claim.recovery_binding, request.recovery_binding) do
        :ok when result.status == :processing -> increment_attempt(target, claim, request)
        :ok -> result
        reason -> target.repo_module.rollback(Result.failure(reason, :sent, :open))
      end
    else
      result
    end
  end

  defp increment_attempt(target, claim, request) do
    # rule:grant-attempt-increment
    sql =
      "UPDATE #{relation(target, "ash_onetime_idempotency_claims")} SET effect_attempt=effect_attempt+1 WHERE logical_partition=$1 AND operation_hash=$2 AND scope_hash=$3 AND key_hash=$4 AND id=$5::uuid AND state='processing' RETURNING #{Enum.join(@idempotency_columns, ", ")}"

    case dispatched_query(
           target,
           sql,
           Tuple.to_list(logical_key(claim)) ++ [dump_uuid(claim.id)]
         ) do
      {:ok, %{num_rows: 1, rows: [row]}} ->
        Result.success(:processing,
          claim: copy_retention(decode_claim(:idempotency, row), request),
          previous_effect_state: claim.effect_state
        )

      {:error, %Result{} = failure} ->
        target.repo_module.rollback(failure)

      _ ->
        target.repo_module.rollback(Result.failure(:store_invariant, :sent, :open))
    end
  end

  # Claim-lock waits accept nil or 1..25_000 milliseconds.
  # Nil leaves the nonce fence path unarmed.
  # The ceiling leaves headroom below the committed-claim worker timeout.
  # Invalid input returns a typed failure rather than raising through rescue layers.
  defp validate_claim_lock_timeout(nil), do: :ok

  defp validate_claim_lock_timeout(lock_timeout_ms)
       when is_integer(lock_timeout_ms) and lock_timeout_ms > 0 and
              lock_timeout_ms <= @max_claim_lock_timeout,
       do: :ok

  defp validate_claim_lock_timeout(_lock_timeout_ms),
    do: {:error, Result.failure(:invalid_request, :not_started, :not_applicable)}

  # Transaction-scoped lock_timeout for the pre-peer claim lock (ADR-0010): bounds how long
  # a same-key waiter blocks on the FOR UPDATE row lock before failing with :lock_timeout
  # (mapped to :request_in_progress by the caller).
  defp arm_claim_lock_timeout(_target, nil), do: :ok

  defp arm_claim_lock_timeout(target, lock_timeout_ms) do
    case dispatched_query(target, "SET LOCAL lock_timeout = #{lock_timeout_ms}", []) do
      {:ok, _result} -> :ok
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp committed_transaction_result({:ok, %Result{} = result}), do: Result.committed(result)

  defp committed_transaction_result({:error, %Result{} = result}) do
    transaction = if result.transaction == :unknown, do: :unknown, else: :rolled_back
    %{result | transaction: transaction}
  end

  defp committed_transaction_result(_other),
    do: Result.failure(:dispatched_unknown, :unknown, :unknown)

  defp receive_committed_claim(
         worker,
         monitor_ref,
         message_ref,
         timeout \\ @committed_claim_timeout
       ) do
    receive do
      {^message_ref, %Result{} = result} ->
        receive do
          {:DOWN, ^monitor_ref, :process, ^worker, :normal} ->
            result

          {:DOWN, ^monitor_ref, :process, ^worker, _reason} ->
            Result.failure(:dispatched_unknown, :unknown, :unknown)
        after
          timeout ->
            Process.demonitor(monitor_ref, [:flush])
            Result.failure(:worker_timeout, :unknown, :unknown)
        end

      {:DOWN, ^monitor_ref, :process, ^worker, _reason} ->
        Result.failure(:dispatched_unknown, :unknown, :unknown)
    after
      timeout ->
        Process.exit(worker, :kill)

        receive do
          {:DOWN, ^monitor_ref, :process, ^worker, _reason} -> :ok
        after
          1_000 -> Process.demonitor(monitor_ref, [:flush])
        end

        Result.failure(:worker_timeout, :unknown, :unknown)
    end
  end

  # Roll and prune reuse the classes already taken by their SQL routines.
  @maintenance_lock_classes %{
    roll: 0x414F524C,
    # rule:maintenance-step-lock-duplicate-class
    cleanup: 0x414F434C,
    reap: 0x414F5241,
    prune: 0x414F5052
  }

  @doc false
  # rule:maintenance-parent-oid-cast
  def maintenance_parent_oid_cast, do: "parent.oid::integer"

  @doc false
  def maintenance_step(target, step, settings, deadline) do
    class = Map.fetch!(@maintenance_lock_classes, step)

    # Resolve the physical parent without requiring privileges on its schema or table.
    lock_sql = """
    -- rule:maintenance-step-lock-waits
    SELECT pg_catalog.pg_try_advisory_xact_lock($1::integer, #{maintenance_parent_oid_cast()})
    FROM pg_catalog.pg_class AS parent
    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = parent.relnamespace
    WHERE namespace.nspname = $2::text AND parent.relname = 'ash_onetime_response_payloads'
      AND parent.relkind = 'p'
    """

    maintenance_transaction(target, deadline, fn query ->
      case query.(lock_sql, [class, target.prefix]) do
        {:ok, %{rows: [[true]]}} -> run_maintenance_step(query, step, settings)
        {:ok, %{rows: [[false]]}} -> :skipped
        {:ok, _} -> {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
        {:error, _} = error -> error
      end
    end)
  end

  defp direct_maintenance_step(target, step, settings, deadline) do
    maintenance_transaction(target, deadline, &run_maintenance_step(&1, step, settings))
  end

  defp run_maintenance_step(query, :roll, settings) do
    with {:ok, count} <-
           maintenance_count(query, "ash_onetime_roll_payload_partitions", "$1::integer", [
             settings.months_ahead
           ]) do
      {:ok, %{partitions_created: count}, %{}}
    end
  end

  # Nonce cleanup runs first. It takes the nonce cleanup bound's key before this step locks any
  # claim row, so an admission holding that key shared never waits on a row the step holds.
  # rule:cleanup-nonce-first
  defp run_maintenance_step(query, :cleanup, settings) do
    with {:ok, nonce} <-
           maintenance_count(query, "ash_onetime_cleanup_nonce", "$1::integer", [
             settings.batch_size
           ]),
         {:ok, expired} <-
           maintenance_count(query, "ash_onetime_expire_responses", "$1::integer", [
             settings.batch_size
           ]),
         {:ok, idempotency} <-
           maintenance_count(query, "ash_onetime_cleanup_idempotency", "$1::integer", [
             settings.batch_size
           ]) do
      {:ok, %{responses_expired: expired, idempotency: idempotency, nonce: nonce}, %{}}
    end
  end

  defp run_maintenance_step(query, :reap, settings) do
    with {:ok, count} <-
           maintenance_count(query, "ash_onetime_reap_idempotency", "$1::integer, $2::bigint", [
             settings.batch_size,
             settings.reap_after
           ]) do
      {:ok, %{reaped: count}, %{}}
    end
  end

  defp run_maintenance_step(query, :prune, settings) do
    lock_budget = Application.get_env(:ash_onetime, :partition_prune_lock_timeout_ms, 2_000)

    if is_integer(lock_budget) and lock_budget in 1..5_000 do
      sql =
        "SELECT #{routine_relation("ash_onetime_prune_payload_partitions")}($1::integer, $2::integer)"

      case query.(sql, [settings.partition_limit, lock_budget]) do
        {:ok, %{rows: [[report]]}} -> decode_prune_report(report)
        {:ok, _} -> {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
        {:error, _} = error -> error
      end
    else
      {:error, Result.failure(:invalid_request, :not_started, :not_applicable)}
    end
  end

  defp maintenance_count(query, function, signature, arguments) do
    case query.("SELECT #{routine_relation(function)}(#{signature})", arguments) do
      {:ok, %{rows: [[count]]}} when is_integer(count) and count >= 0 -> {:ok, count}
      {:ok, _} -> {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
      {:error, _} = error -> error
    end
  end

  @prune_refusal_reasons %{
    "missing" => :missing,
    "not_plain_child" => :not_plain_child,
    "not_owner" => :not_owner,
    "force_reapplied" => :force_reapplied,
    "lock_unavailable" => :lock_unavailable,
    "ddl_blocked" => :ddl_blocked
  }

  defp decode_prune_report(%{"dropped" => dropped, "kept" => kept, "refusals" => refusals})
       when is_integer(dropped) and dropped >= 0 and is_integer(kept) and kept >= 0 and
              is_map(refusals) do
    if Enum.all?(refusals, fn {key, count} ->
         Map.has_key?(@prune_refusal_reasons, key) and is_integer(count) and count > 0
       end) do
      {:ok, %{payload_partitions: dropped, payload_partitions_kept: kept},
       Map.new(refusals, fn {key, count} -> {Map.fetch!(@prune_refusal_reasons, key), count} end)}
    else
      {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
    end
  end

  defp decode_prune_report(_report),
    do: {:error, Result.failure(:store_invariant, :sent, :rolled_back)}

  @doc false
  def maintenance_status(target, deadline, reap_after, roles) do
    maintenance_transaction(target, deadline, fn query ->
      sql = """
      SELECT (#{routine_relation("ash_onetime_maintenance_status")}() ||
                pg_catalog.jsonb_build_object('observed_at', pg_catalog.transaction_timestamp()))
      """

      with {:ok, schema} <- maintenance_schema(target, deadline),
           :ok <- maintenance_privileges(query, schema, roles),
           {:ok, _} <-
             query.("SELECT pg_catalog.set_config('ash_onetime.reap_after', $1::text, true)", [
               Integer.to_string(reap_after)
             ]),
           {:ok, %{rows: [[facts]]}} when is_map(facts) <- query.(sql, []) do
        {:ok, facts}
      else
        {:error, _} = error -> error
        _other -> {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
      end
    end)
  end

  defp maintenance_privileges(query, prefix, {maintainer, readers}) do
    schema = routine_schema(prefix)

    identities = [
      "ash_onetime_expire_responses(integer)",
      "ash_onetime_cleanup_idempotency(integer)",
      "ash_onetime_cleanup_nonce(integer)",
      "ash_onetime_reap_idempotency(integer,bigint)",
      "ash_onetime_prune_payload_partitions(integer,integer)",
      "ash_onetime_roll_payload_partitions(integer)"
    ]

    sql = """
    WITH maintainer AS (
      SELECT oid FROM pg_catalog.pg_roles WHERE rolname = $1
    ), readers AS (
      SELECT r.oid FROM pg_catalog.unnest($2::text[]) declared
      LEFT JOIN pg_catalog.pg_roles r ON r.rolname = declared
    ), status AS (
      SELECT pg_catalog.to_regprocedure(pg_catalog.format('%I.ash_onetime_maintenance_status()', $3::text)) AS oid
    )
    SELECT (SELECT oid IS NOT NULL FROM status),
           EXISTS (
             SELECT FROM maintainer, status
             WHERE pg_catalog.has_schema_privilege(maintainer.oid, pg_catalog.to_regnamespace($3::text), 'USAGE')
               AND pg_catalog.has_function_privilege(maintainer.oid, status.oid, 'EXECUTE')
               AND NOT EXISTS (
                 SELECT FROM pg_catalog.unnest($4::text[]) step
                 WHERE pg_catalog.has_function_privilege(maintainer.oid,
                   pg_catalog.to_regprocedure(pg_catalog.format('%I.%s', $3::text, step)),
                   'EXECUTE') IS DISTINCT FROM true
               )
               AND (pg_catalog.pg_has_role(current_user, maintainer.oid, 'USAGE')
                 OR EXISTS (SELECT FROM readers WHERE pg_catalog.pg_has_role(current_user, readers.oid, 'USAGE')))
           )
           AND NOT EXISTS (
             SELECT FROM readers, status WHERE readers.oid IS NULL
                OR pg_catalog.has_schema_privilege(readers.oid, pg_catalog.to_regnamespace($3::text), 'USAGE') IS DISTINCT FROM true
                OR pg_catalog.has_function_privilege(readers.oid, status.oid, 'EXECUTE') IS DISTINCT FROM true
           )
           AND (SELECT pg_catalog.has_function_privilege(current_user, oid, 'EXECUTE') FROM status)
    """

    maintenance_privilege_result(query.(sql, [maintainer, readers, schema, identities]))
  end

  defp maintenance_privilege_result({:ok, %{rows: [[true, true]]}}), do: :ok

  defp maintenance_privilege_result({:ok, %{rows: [[false, _]]}}),
    do: {:error, Result.failure(:maintenance_not_installed, :sent, :rolled_back)}

  defp maintenance_privilege_result({:ok, _}),
    do: {:error, Result.failure(:maintenance_not_permitted, :sent, :rolled_back)}

  defp maintenance_privilege_result({:error, _} = error), do: error

  @doc false
  def maintenance_read(target, deadline, callback),
    do: maintenance_transaction(target, deadline, callback)

  defp maintenance_transaction(target, deadline, callback) do
    with_dynamic_repo(target, fn -> open_maintenance_transaction(target, deadline, callback) end)
    |> case do
      {:ok, value} -> value
      {:error, error} -> classify_maintenance_error(error)
    end
  rescue
    _exception -> Result.failure(:dispatched_unknown, :unknown, :unknown)
  catch
    :exit, _reason -> Result.failure(:disconnected, :unknown, :unknown)
  end

  defp open_maintenance_transaction(target, deadline, callback) do
    # rule:maintenance-transaction
    if target.repo_module.in_transaction?() do
      {:error, Result.failure(:in_transaction, :not_started, :open)}
    else
      run_maintenance_transaction(target, deadline, callback)
    end
  end

  defp run_maintenance_transaction(target, deadline, callback) do
    with {:ok, remaining, _bound} <- Deadline.remaining(deadline) do
      target.repo_module.transaction(
        fn -> run_maintenance_callback(target, deadline, callback) end,
        timeout: remaining
      )
    end
  end

  defp run_maintenance_callback(target, deadline, callback) do
    query = &maintenance_query(target, deadline, &1, &2)

    case callback.(query) do
      {:error, error} -> target.repo_module.rollback(classify_maintenance_error(error))
      value -> value
    end
  end

  # The only interpolation is an integer bound and schema-qualified package routines.
  # sobelow_skip ["SQL.Query"]
  defp maintenance_query(target, deadline, sql, arguments) do
    with {:ok, sql} <- maintenance_sql(target, deadline, sql),
         {:ok, remaining, bound} <- Deadline.remaining(deadline),
         # rule:maintenance-caller-timeout
         {:ok, _} <-
           SQL.query(target.dynamic_repo, "SET LOCAL statement_timeout = #{bound}", [],
             timeout: remaining
           ),
         {:ok, remaining, _bound} <- Deadline.remaining(deadline),
         true <- remaining > bound do
      SQL.query(target.dynamic_repo, sql, arguments, timeout: remaining)
    else
      false -> {:error, Result.failure(:maintenance_timeout, :not_started, :not_applicable)}
      {:error, _} = error -> error
    end
  end

  defp routine_relation(name), do: @routine_schema_placeholder <> "." <> quote_identifier(name)

  defp maintenance_sql(target, deadline, sql) do
    if String.contains?(sql, @routine_schema_placeholder) do
      with {:ok, schema} <- maintenance_schema(target, deadline) do
        {:ok,
         String.replace(
           sql,
           @routine_schema_placeholder,
           quote_identifier(routine_schema(schema))
         )}
      end
    else
      {:ok, sql}
    end
  end

  defp maintenance_schema(%Target{prefix: prefix}, _deadline) when is_binary(prefix),
    do: {:ok, prefix}

  defp maintenance_schema(target, deadline) do
    sql = """
    SELECT n.nspname FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = pg_catalog.to_regclass($1::text)
    """

    parameters = [relation(target, "ash_onetime_response_payloads")]

    case maintenance_query(target, deadline, sql, parameters) do
      {:ok, %{rows: [[schema]]}} -> {:ok, schema}
      {:ok, _} -> {:error, Result.failure(:store_invariant, :sent, :rolled_back)}
      {:error, _} = error -> error
    end
  end

  # rule:maintenance-classify-result
  defp classify_maintenance_error(%Result{} = result), do: result

  # rule:maintenance-classify-arguments
  defp classify_maintenance_error(%Postgrex.Error{postgres: %{pg_code: "22023"}}),
    do: Result.failure(:invalid_request, :sent, :rolled_back)

  # rule:maintenance-classify-timeout
  defp classify_maintenance_error(%Postgrex.Error{postgres: %{pg_code: "57014"}}),
    do: Result.failure(:maintenance_timeout, :sent, :rolled_back)

  # rule:maintenance-classify-lock
  defp classify_maintenance_error(%Postgrex.Error{postgres: %{pg_code: "55P03"}}),
    do: Result.failure(:lock_unavailable, :sent, :rolled_back)

  # rule:maintenance-classify-privilege
  defp classify_maintenance_error(%Postgrex.Error{postgres: %{code: :insufficient_privilege}}),
    do: Result.failure(:maintenance_not_permitted, :sent, :rolled_back)

  # rule:maintenance-classify-isolation
  defp classify_maintenance_error(%Postgrex.Error{postgres: %{code: :active_sql_transaction}}),
    do: Result.failure(:unsupported_isolation, :sent, :rolled_back)

  defp classify_maintenance_error(%Postgrex.Error{
         postgres: %{code: :raise_exception, message: message}
       }) do
    reason =
      cond do
        # rule:maintenance-classify-blinded
        String.starts_with?(message, "maintenance_blinded:") -> :maintenance_blinded
        # rule:maintenance-classify-dependency
        String.starts_with?(message, "untrusted_dependency:") -> :untrusted_dependency
        # rule:maintenance-classify-blocked
        String.starts_with?(message, "prune_blocked:") -> :prune_blocked
        # rule:maintenance-classify-raised-other
        true -> :store_invariant
      end

    Result.failure(reason, :sent, :rolled_back)
  end

  # rule:maintenance-classify-fallback
  defp classify_maintenance_error(error), do: classify_query_error(error)

  defp validate_request(%Request{strategy: :idempotency, retention_seconds: retention_seconds})
       when is_integer(retention_seconds) and retention_seconds > 0 and
              retention_seconds <= @max_retention_seconds,
       do: :ok

  defp validate_request(%Request{
         strategy: :one_time_nonce,
         verified: verified,
         max_age: max_age,
         retain_for: retain_for,
         clock_skew: skew,
         clock: clock
       })
       when is_list(verified) and verified != [] and is_integer(max_age) and max_age >= 0 and
              is_integer(skew) and skew >= 0 and is_atom(clock) do
    if is_nil(retain_for) or AshOnetime.Window.valid_retention?(max_age, retain_for, skew),
      do: :ok,
      else: {:error, :invalid_request}
  end

  defp validate_request(_request), do: {:error, :invalid_request}

  defp validate_nonce(%Request{
         verified: verified_facts,
         max_age: max_age,
         retain_for: retain_for,
         clock_skew: skew,
         clock: clock
       }) do
    evaluated_at = clock.now()

    # rule:nonce-retention-acceptance
    with :ok <- validate_verified_facts(verified_facts, evaluated_at, max_age, skew),
         # rule:nonce-retention-duration
         # rule:nonce-retention-legacy-skew
         {:ok, aggregate} <- aggregate_verified_facts(verified_facts, retain_for || max_age, skew),
         # rule:nonce-swept-max-age
         {:ok, swept_after} <- swept_after(verified_facts, max_age, skew) do
      {:ok, Map.put(aggregate, :swept_after, swept_after)}
    else
      _other -> {:error, :invalid_nonce_window}
    end
  rescue
    _exception -> {:error, :invalid_nonce_window}
  catch
    # rule:transaction-store-rollback-propagation
    :throw, {DBConnection, connection_reference, _reason} = rollback
    when is_reference(connection_reference) ->
      throw(rollback)

    _kind, _reason ->
      {:error, :invalid_nonce_window}
  end

  # Every claim cleanup could remove kept at least this deadline, because retain_for is at least
  # max_age. A retry that presents a longer retain_for therefore cannot move past the bound.
  defp swept_after(facts, acceptance, skew) do
    deadlines = Enum.map(facts, &AshOnetime.Window.cleanup_after(&1.issued_at, acceptance, skew))

    if Enum.all?(deadlines, &match?(%DateTime{}, &1)),
      do: {:ok, Enum.max(deadlines, DateTime)},
      else: {:error, :invalid_nonce_window}
  end

  defp validate_verified_facts(verified_facts, evaluated_at, max_age, skew) do
    # rule:composite-sibling-validation
    if Enum.all?(verified_facts, &valid_verified_fact?(&1, evaluated_at, max_age, skew)) do
      :ok
    else
      {:error, :invalid_nonce_window}
    end
  end

  defp valid_verified_fact?(
         %AshOnetime.Verified{issued_at: %DateTime{} = issued_at, expires_at: expires_at},
         evaluated_at,
         max_age,
         skew
       ),
       do: AshOnetime.Window.validate(issued_at, expires_at, evaluated_at, max_age, skew) == :ok

  defp valid_verified_fact?(_verified, _evaluated_at, _max_age, _skew), do: false

  defp aggregate_verified_facts([verified], retain_for, skew) do
    {:ok,
     %{
       issued_at: verified.issued_at,
       expires_at: verified.expires_at,
       verifier_id: verified.verifier_id,
       cleanup_after: AshOnetime.Window.cleanup_after(verified.issued_at, retain_for, skew)
     }}
  end

  defp aggregate_verified_facts(verified_facts, retain_for, skew) do
    latest = Enum.max_by(verified_facts, & &1.issued_at, DateTime)

    cleanup_after =
      verified_facts
      |> Enum.map(&AshOnetime.Window.cleanup_after(&1.issued_at, retain_for, skew))
      # rule:composite-cleanup
      |> Enum.max(DateTime)

    # rule:composite-verifier-order
    verifier_ids = Enum.map(verified_facts, & &1.verifier_id)

    case AshOnetime.Fingerprint.compute(%{domain: :nonce_verifiers, ordered: verifier_ids}) do
      {:ok, digest} ->
        {:ok,
         %{
           # rule:composite-clock
           issued_at: latest.issued_at,
           # rule:composite-expiry
           expires_at: nil,
           verifier_id: Base.url_encode64(digest, padding: false),
           cleanup_after: cleanup_after
         }}

      _other ->
        {:error, :invalid_nonce_window}
    end
  end

  defp validate_completion(codec, digest, encoded_response) do
    if is_binary(codec) and byte_size(codec) > 0 and byte_size(codec) <= @max_codec_bytes and
         is_binary(digest) and byte_size(digest) == 32 and is_binary(encoded_response) and
         byte_size(encoded_response) <= @payload_ceiling and
         fixed_digest_equal?(:crypto.hash(:sha256, encoded_response), digest) do
      :ok
    else
      {:error, :invalid_request}
    end
  end

  # Use constant-time, size-guarded digest equality.
  # Admission and cache comparisons follow the same rule.
  # The size guard rejects malformed digests before comparison.
  # Keep the rule consistent at every comparison site.
  defp fixed_digest_equal?(left, right)
       when is_binary(left) and byte_size(left) == 32 and is_binary(right) and
              byte_size(right) == 32,
       do: :crypto.hash_equals(left, right)

  defp fixed_digest_equal?(_left, _right), do: false

  # rule:completion-transaction
  defp transaction_preconditions(target) do
    if target.repo_module.in_transaction?() do
      case dispatched_query(target, "SHOW transaction_isolation", []) do
        {:ok, %{rows: [["read committed"]]}} -> installed_external_state(target)
        {:ok, _result} -> {:error, Result.failure(:unsupported_isolation, :sent, :open)}
        {:error, %Result{} = result} -> {:error, result}
      end
    else
      {:error, Result.failure(:not_in_transaction, :not_started, :open)}
    end
  end

  defp installed_external_state(target) do
    sql = """
    SELECT count(*) = 10 AND to_regclass($2::text) IS NOT NULL
      -- rule:installed-nonce-cleanup-bound
      AND to_regclass($3::text) IS NOT NULL
    FROM pg_catalog.pg_attribute
    WHERE attrelid = to_regclass($1::text) AND NOT attisdropped
      AND attname IN ('hold_reference', 'effect_local', 'effect_attempt',
                      'response_retain_until', 'response_expired_at', 'recovery_context',
                      'recovery_tenant', 'recovery_codec', 'recovery_response_digest',
                      'recovery_binding_digest')
    """

    case dispatched_query(target, sql, [
           relation(target, "ash_onetime_idempotency_claims"),
           relation(target, "ash_onetime_effect_outcomes"),
           relation(target, "ash_onetime_nonce_cleanup_bound")
         ]) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, _} -> {:error, Result.failure(:install_mismatch, :sent, :open)}
      {:error, %Result{} = result} -> {:error, result}
    end
  end

  defp with_checkout(target, callback, options \\ []) do
    previous_phase = Process.get(@phase_key)
    Process.put(@phase_key, :not_started)

    try do
      with_dynamic_repo(target, fn ->
        try do
          with_checkout_deadline(target, options, fn deadline ->
            target.repo_module.checkout(callback, timeout: Deadline.time_left(deadline))
          end)
        rescue
          _exception -> classify_raised_failure()
        catch
          :throw, {DBConnection, _connection, _reason} = rollback -> throw(rollback)
          :exit, _reason -> classify_raised_failure()
          _kind, _reason -> classify_raised_failure()
        end
      end)
    after
      restore_process_value(@phase_key, previous_phase)
    end
  end

  defp with_checkout_deadline(target, options, callback) do
    inherited = Process.get(query_deadline_key(target))

    timeout_option =
      case Keyword.fetch(options, :timeout) do
        :error when not is_nil(target.query_timeout) -> {:ok, target.query_timeout}
        option -> option
      end

    case {inherited, timeout_option} do
      {nil, :error} ->
        %{opts: defaults} = Ecto.Adapter.lookup_meta(target.dynamic_repo)
        timeout = Keyword.get(defaults, :timeout, @ecto_query_timeout)
        with_store_deadline(target, timeout, callback)

      {nil, {:ok, timeout}} ->
        with_store_deadline(target, timeout, callback)

      {deadline, :error} ->
        callback.(deadline)

      {deadline, {:ok, :infinity}} ->
        callback.(deadline)

      {deadline, {:ok, timeout}} when is_integer(timeout) ->
        with_store_deadline(target, min(timeout, Deadline.time_left(deadline)), callback)

      {_deadline, {:ok, timeout}} ->
        with_store_deadline(target, timeout, callback)
    end
  end

  defp query_deadline_key(target), do: {@query_deadline_key, target.dynamic_repo}

  defp with_worker_deadline(target, callback) do
    with_store_deadline(target, @worker_ecto_timeout, fn _deadline -> callback.() end)
  end

  defp with_store_deadline(target, timeout, callback) do
    case Deadline.store(timeout) do
      {:ok, deadline} ->
        key = query_deadline_key(target)
        previous = Process.put(key, deadline)

        try do
          callback.(deadline)
        after
          restore_process_value(key, previous)
        end

      {:error, %Result{} = failure} ->
        failure
    end
  end

  defp with_read_transaction(target, callback) do
    if target.repo_module.in_transaction?() do
      callback.()
    else
      run_read_transaction(target, callback)
    end
  end

  defp run_read_transaction(target, callback) do
    timeout = target |> query_deadline_key() |> Process.get() |> Deadline.time_left()
    transaction = fn -> read_or_rollback(target, callback) end

    case target.repo_module.transaction(transaction, timeout: timeout) do
      {:ok, value} -> value
      {:error, failure} -> failure
    end
  end

  defp read_or_rollback(target, callback) do
    case callback.() do
      {:error, _} = failure -> target.repo_module.rollback(failure)
      %Result{status: :failure} = failure -> target.repo_module.rollback(failure)
      value -> value
    end
  end

  def with_dynamic_repo(target, callback) do
    previous_repo = target.repo_module.get_dynamic_repo()
    target.repo_module.put_dynamic_repo(target.dynamic_repo)

    try do
      callback.()
    after
      target.repo_module.put_dynamic_repo(previous_repo)
    end
  end

  # Callers build statements in this module with quoted identifiers and bound values.
  # sobelow_skip ["SQL.Query"]
  defp dispatched_query(target, sql, parameters) do
    Process.put(@phase_key, :sent)

    # rule:r_iso_backend_copy
    case store_query(target, sql, parameters) do
      {:ok, result} ->
        {:ok, result}

      {:error, error} ->
        {:error, classify_query_error(error)}
        # -- end-rule:r_iso_backend_copy
    end
  rescue
    _exception -> {:error, Result.failure(:dispatched_unknown, :unknown, :unknown)}
  catch
    :exit, _reason -> {:error, Result.failure(:disconnected, :unknown, :unknown)}
    _kind, _reason -> {:error, Result.failure(:dispatched_unknown, :unknown, :unknown)}
  end

  # Arm a local bound in the transaction that owns the work and restore the
  # caller's prior value when the transaction remains usable.
  # sobelow_skip ["SQL.Query"]
  defp store_query(target, sql, parameters, options \\ []) do
    deadline = Process.get(query_deadline_key(target))
    repo = target.dynamic_repo

    with {:ok, remaining, bound} <- store_time(deadline),
         # rule:store-statement-timeout
         # rule:pc_o4_store_bound_copy
         {:ok, %{rows: [[previous]]}} <-
           SQL.query(repo, @arm_statement_timeout, [bound], [timeout: remaining] ++ options) do
      remaining = Deadline.time_left(deadline)

      result =
        if remaining == :infinity or remaining > bound do
          SQL.query(repo, sql, parameters, [timeout: remaining] ++ options)
        else
          {:error, Result.failure(:store_failure, :not_started, :open)}
        end

      restore_statement_timeout(repo, previous, options, deadline, result)
    end
  end

  defp store_time(deadline) do
    case Deadline.remaining(deadline) do
      {:ok, _, _} = available -> available
      {:error, %Result{}} -> {:error, Result.failure(:store_failure, :not_started, :open)}
    end
  end

  defp restore_statement_timeout(
         _repo,
         _previous,
         _options,
         _deadline,
         {:error, %DBConnection.ConnectionError{}} = result
       ),
       do: result

  defp restore_statement_timeout(repo, previous, options, deadline, result) do
    if match?({:error, %Postgrex.Error{}}, result) and options[:mode] != :savepoint do
      result
    else
      reset_statement_timeout(repo, previous, options, Deadline.time_left(deadline), result)
    end
  end

  defp reset_statement_timeout(repo, previous, options, timeout, result)
       when timeout == :infinity or timeout > 0 do
    case SQL.query(
           repo,
           @restore_statement_timeout,
           [Integer.to_string(previous)],
           [timeout: timeout] ++ options
         ) do
      {:ok, _} -> result
      {:error, _} = error -> error
    end
  end

  defp reset_statement_timeout(_repo, _previous, _options, _timeout, _result),
    do: {:error, Result.failure(:store_failure, :sent, :rolled_back)}

  defp classify_query_error(%Result{} = result), do: result

  # rule:query-classify-privilege
  defp classify_query_error(%Postgrex.Error{postgres: %{code: :insufficient_privilege}}) do
    # Per-child prune failures become kept/refused outcomes inside the owner-owned routine.
    # A privilege failure reaching this classifier is an ordinary store-query failure.
    Result.failure(:store_invariant, :sent, :rolled_back)
  end

  # rule:query-classify-lock
  defp classify_query_error(%Postgrex.Error{postgres: %{code: code}})
       when code in [:lock_not_available, :lock_timeout] do
    Result.failure(:lock_timeout, :sent, :rolled_back)
  end

  # Statement completion unknown: the server cannot say whether the statement committed.
  # rule:query-classify-completion-unknown
  defp classify_query_error(%Postgrex.Error{postgres: %{pg_code: "40003"}}) do
    Result.failure(:dispatched_unknown, :unknown, :unknown)
  end

  # A lost or terminating session: connection exceptions (08), idle-session and idle-in-
  # transaction terminations (25P03, 57P05), and server shutdown or restart (57P01-57P04).
  # rule:query-classify-connection
  defp classify_query_error(%Postgrex.Error{postgres: %{pg_code: <<"08", _::binary>>}}),
    do: Result.failure(:disconnected, :unknown, :unknown)

  # rule:query-classify-shutdown
  defp classify_query_error(%Postgrex.Error{postgres: %{pg_code: <<"57P", _::binary>>}}),
    do: Result.failure(:disconnected, :unknown, :unknown)

  # rule:query-classify-idle
  defp classify_query_error(%Postgrex.Error{postgres: %{pg_code: "25P03"}}),
    do: Result.failure(:disconnected, :unknown, :unknown)

  # Transient server conditions that roll the statement back: a canceled statement (57014),
  # transaction rollback (40: serialization failure, deadlock), insufficient resources (53)
  # and system errors (58). The store did not change; the request can be retried.
  # rule:query-classify-transient
  defp classify_query_error(%Postgrex.Error{postgres: %{pg_code: pg_code}})
       when pg_code == "57014" or binary_part(pg_code, 0, 2) in ["40", "53", "58"] do
    Result.failure(:store_failure, :sent, :rolled_back)
  end

  # rule:query-classify-postgres-other
  defp classify_query_error(%Postgrex.Error{}) do
    Result.failure(:store_invariant, :sent, :rolled_back)
  end

  # rule:query-connection-error
  defp classify_query_error(%DBConnection.ConnectionError{}) do
    Result.failure(:disconnected, :unknown, :unknown)
  end

  # rule:query-other-error
  defp classify_query_error(_error) do
    Result.failure(:dispatched_unknown, :unknown, :unknown)
  end

  defp classify_raised_failure do
    case Process.get(@phase_key) do
      # rule:raised-before-checkout
      :not_started -> Result.failure(:checkout_unavailable, :not_started, :not_applicable)
      # rule:raised-after-dispatch
      :sent -> Result.failure(:dispatched_unknown, :unknown, :unknown)
    end
  end

  defp rollback_invariant(target, %Result{} = result) do
    target.repo_module.rollback(result)
  end

  defp rollback_completion(target, %Result{} = result) do
    transaction = if result.transaction == :unknown, do: :unknown, else: :rolled_back
    rollback_invariant(target, %{result | transaction: transaction})
  end

  defp decode_claim(:idempotency, [
         id,
         logical_partition,
         operation_hash,
         scope_hash,
         key_hash,
         fingerprint,
         state,
         response_partition,
         response_codec,
         response_digest,
         hold_reference,
         admitted_at,
         retain_until,
         inserted_at,
         effect_local,
         effect_attempt,
         response_retain_until,
         response_expired_at
         | binding
       ]) do
    claim = %Claim{
      strategy: :idempotency,
      id: decode_uuid(id),
      logical_partition: logical_partition,
      operation_hash: operation_hash,
      scope_hash: scope_hash,
      key_hash: key_hash,
      fingerprint: fingerprint,
      state: String.to_existing_atom(state),
      response_partition: response_partition,
      response_codec: response_codec,
      response_digest: response_digest,
      hold_reference: hold_reference,
      admitted_at: admitted_at,
      retain_until: retain_until,
      inserted_at: inserted_at,
      effect_local: effect_local,
      effect_attempt: effect_attempt,
      # rule:pc_o4_response_deadline_copy
      response_retain_until: response_retain_until,
      # -- end-rule:pc_o4_response_deadline_copy
      response_expired_at: response_expired_at,
      recovery_binding: Binding.from_columns(binding)
    }

    %{claim | effect_state: effect_state(claim, nil)}
  end

  defp decode_claim(:one_time_nonce, [
         id,
         logical_partition,
         operation_hash,
         scope_hash,
         key_hash,
         issued_at,
         expires_at,
         verifier_id,
         admitted_at,
         retain_until,
         inserted_at
       ]) do
    %Claim{
      strategy: :one_time_nonce,
      id: decode_uuid(id),
      logical_partition: logical_partition,
      operation_hash: operation_hash,
      scope_hash: scope_hash,
      key_hash: key_hash,
      issued_at: issued_at,
      expires_at: expires_at,
      verifier_id: verifier_id,
      admitted_at: admitted_at,
      retain_until: retain_until,
      inserted_at: inserted_at
    }
  end

  # rule:effect-classify-local
  defp effect_state(%Claim{effect_local: true}, _), do: :local
  # rule:effect-classify-resolved
  defp effect_state(%Claim{state: :complete, effect_attempt: 0}, _), do: :resolved
  # rule:effect-classify-finalized
  defp effect_state(%Claim{state: :complete}, _), do: :finalized
  # rule:effect-classify-unknown
  defp effect_state(%Claim{effect_attempt: 0}, _), do: :unknown
  # rule:effect-classify-held
  defp effect_state(_claim, "held"), do: :held
  # rule:effect-classify-absent-proven
  defp effect_state(_claim, "absent_proven"), do: :absent_proven
  # rule:effect-classify-unresolved
  defp effect_state(_claim, _), do: :unresolved

  defp decode_uuid(<<_::128>> = binary), do: Ecto.UUID.load!(binary)
  defp decode_uuid(uuid) when is_binary(uuid), do: uuid

  defp dump_uuid(<<_::128>> = binary), do: binary
  defp dump_uuid(uuid), do: Ecto.UUID.dump!(uuid)

  defp logical_key(%{
         logical_partition: logical_partition,
         operation_hash: operation_hash,
         scope_hash: scope_hash,
         key_hash: key_hash
       }) do
    {logical_partition, operation_hash, scope_hash, key_hash}
  end

  defp logical_key(%Target{logical_partition: logical_partition}, %{
         operation_hash: operation_hash,
         scope_hash: scope_hash,
         key_hash: key_hash
       }) do
    {logical_partition, operation_hash, scope_hash, key_hash}
  end

  defp relation(%Target{prefix: nil}, name), do: quote_identifier(name)

  defp relation(%Target{prefix: prefix}, name) do
    # rule:prefix-routing
    quote_identifier(prefix) <> "." <> quote_identifier(name)
  end

  defp quote_identifier(value), do: ~s("#{String.replace(value, "\"", "\"\"")}")

  # PostgreSQL silently truncates identifiers at 63 bytes (NAMEDATALEN), so two context
  # tenants sharing a 63-byte prefix would route to the same physical schema. Fail closed
  # on an over-long prefix, matching the maintenance entry point.
  # rule:prefix-length-bound
  defp valid_prefix?(value) do
    is_binary(value) and byte_size(value) in 1..63 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp valid_logical_partition?(value) do
    is_binary(value) and byte_size(value) in 1..@max_logical_partition_bytes and
      String.valid?(value) and not String.contains?(value, <<0>>)
  end

  defp restore_process_value(key, nil), do: Process.delete(key)
  defp restore_process_value(key, value), do: Process.put(key, value)
end
