# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Recovery do
  @moduledoc """
  Reads the external-effect ledger through authorized Ash actions.

  See [Recovery by claim ID](../../documentation/topics/admission/external-effects.md#recovery-by-claim-id).

  A claim id identifies a recovery point. Each call still needs the recovery action's
  policies and the persisted ownership check. Pass the actor, tenant and any dynamic
  Repo selection from trusted application context.
  """

  alias AshOnetime.{Admission, Error, ExternalRecovery, RecoveryInput, Response}
  alias AshOnetime.Recovery.{Binding, Page, Result}
  alias AshOnetime.Resource.Info
  alias AshOnetime.Store.Postgres
  alias AshOnetime.Store.Result, as: StoreResult

  @max_page_size 100
  @default_page_size 25
  @ash_options [
    actor: [type: :any],
    authorize?: [type: {:in, [true]}, default: true],
    context: [type: :map, default: %{}],
    domain: [type: :atom],
    scope: [type: :any],
    tenant: [type: :any],
    tracer: [type: {:or, [:atom, {:list, :atom}]}]
  ]
  @page_options [
    limit: [type: {:in, 1..@max_page_size}, default: @default_page_size],
    after: [type: {:or, [:string, {:in, [nil]}]}]
  ]
  @action_options Spark.Options.new!(@ash_options)
  @pending_options Spark.Options.new!(@ash_options ++ @page_options)

  @doc "Reads the derived claim state without admitting a new attempt or contacting the peer."
  @spec state(module(), atom(), Ecto.UUID.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def state(resource, protection, claim_id, opts \\ []) do
    dispatch(resource, protection, :state, %{claim_id: claim_id}, opts)
  end

  @doc """
  Lists up to `limit` pending claim ids from one bounded window, default #{@default_page_size}
  and maximum #{@max_page_size}. Set `after` to the previous page's `next` cursor. An empty page
  may have a cursor when the scanned claims belonged to other callers.
  """
  @spec pending(module(), atom(), keyword()) :: {:ok, Page.t()} | {:error, term()}
  def pending(resource, protection, opts \\ []) do
    dispatch(resource, protection, :pending, %{}, opts)
  end

  @doc false
  @spec recover_claim(module(), atom(), Ecto.UUID.t(), keyword()) ::
          {:ok, Result.t()} | {:error, term()}
  def recover_claim(resource, protection, claim_id, opts) do
    dispatch(resource, protection, :recover, %{claim_id: claim_id}, opts)
  end

  defp dispatch(resource, action, mode, params, opts) do
    with {:ok, opts} <- validate_options(mode, opts),
         {:ok, name} <- recovery_action(resource, action, mode),
         {:ok, input} <- recovery_input(resource, name, params, opts),
         %{type: type} <- Ash.Resource.Info.action(resource, action),
         {:ok, target} <- action_target(input, type),
         true <- same_transaction_target?(target) do
      input = %{input | context: without_repo(input.context)}
      input = Ash.ActionInput.set_context(input, %{private: %{ash_onetime_recovery_mode: mode}})

      Postgres.with_dynamic_repo(target, fn -> run_recovery_action(input) end)
    else
      {:error, %Error{}} = error -> error_class(error)
      %StoreResult{reason: reason} -> error_class(store_error(reason))
      false -> error_class(invalid_request())
      nil -> error_class(not_found())
    end
  end

  defp run_recovery_action(input) do
    case Ash.run_action(input, authorize?: true) do
      {:error, error} = result ->
        if Error.code(error) == :claim_not_found, do: error_class(not_found()), else: result

      result ->
        result
    end
  end

  defp validate_options(mode, opts) do
    schema = if mode == :pending, do: @pending_options, else: @action_options

    with true <- Keyword.keyword?(opts),
         {:ok, validated} <- Spark.Options.validate(opts, schema),
         true <- valid_context?(validated[:context]) do
      {:ok, validated}
    else
      _invalid -> invalid_request()
    end
  end

  defp valid_context?(context) when is_map(context) do
    Enum.all?([:private, :shared, :data_layer], &is_map(Map.get(context, &1, %{}))) and
      is_map(Map.get(Map.get(context, :shared, %{}), :data_layer, %{}))
  end

  defp valid_context?(_context), do: false

  defp recovery_action(resource, action, mode) when is_atom(resource) and is_atom(action) do
    with %{recovery: %{} = declaration} <- Info.protection(resource, action),
         name when is_atom(name) and not is_nil(name) <- declared_action(declaration, mode) do
      {:ok, name}
    else
      _undeclared -> not_found()
    end
  end

  defp recovery_action(_resource, _action, _mode), do: invalid_request()

  defp declared_action(declaration, :pending), do: declaration.pending
  defp declared_action(declaration, _mode), do: declaration.action

  defp recovery_input(resource, name, params, opts) do
    {args, opts} = Keyword.split(opts, [:limit, :after])
    input = Ash.ActionInput.for_action(resource, name, Enum.into(args, params), opts)

    if valid_context?(input.context), do: {:ok, input}, else: invalid_request()
  rescue
    _error in [Ash.Error.Invalid, BadMapError, Protocol.UndefinedError] ->
      invalid_request()
  end

  defp without_repo(context) do
    context = Map.update(context, :data_layer, %{}, &Map.delete(&1, :repo))

    case context[:shared] do
      %{data_layer: layer} when is_map(layer) ->
        put_in(context, [:shared, :data_layer], Map.delete(layer, :repo))

      _other ->
        context
    end
  end

  defp error_class({:error, error}), do: {:error, Ash.Error.to_error_class(error)}

  defp same_transaction_target?(target) do
    current = target.repo_module.get_dynamic_repo()

    # rule:recovery-repo-transaction
    not target.repo_module.in_transaction?() or target.dynamic_repo == current or
      same_repo_process?(target.dynamic_repo, current)
  end

  defp same_repo_process?(left, right) do
    case {GenServer.whereis(left), GenServer.whereis(right)} do
      {pid, pid} when is_pid(pid) -> true
      _other -> false
    end
  end

  @doc false
  def run(input, [protection: action], %{authorize?: true} = ash_context) do
    mode = get_in(input.context, [:private, :ash_onetime_recovery_mode]) || :recover
    id = Ash.ActionInput.get_argument(input, :claim_id)

    with %{recovery: %{action: name} = declaration} = protection <-
           Info.protection(input.resource, action),
         true <- name == input.action.name,
         :ok <- guard_mode(mode, input.resource, action),
         {:ok, target, operation, tenant, context} <- locate(input, action, ash_context),
         {:ok, %{effect_attempt: attempt} = claim} when attempt > 0 <-
           Postgres.recovery_claim(target, operation, tenant, id),
         # rule:recovery-authorization-before-grant
         {:ok, value} <-
           Binding.authorize(claim.recovery_binding, declaration, tenant, context) do
      case mode do
        :state -> {:ok, result(claim, claim.effect_state)}
        :recover -> recover(target, protection, claim, value, input, context)
      end
    else
      {:error, %Error{}} = error -> error
      %StoreResult{reason: reason} -> store_error(reason)
      {:error, %StoreResult{reason: reason}} -> store_error(reason)
      _refused -> not_found()
    end
  end

  def run(_input, _opts, _context), do: invalid_request()

  @doc false
  def run_pending(input, [protection: action], %{authorize?: true} = ash_context) do
    limit = Ash.ActionInput.get_argument(input, :limit)
    cursor = Ash.ActionInput.get_argument(input, :after)

    with %{recovery: %{pending: name} = declaration} <- Info.protection(input.resource, action),
         true <- name == input.action.name,
         {:ok, cursor} <- decode_cursor(cursor),
         {:ok, target, operation, tenant, context} <- locate(input, action, ash_context),
         {:ok, rows} <- Postgres.pending_recovery(target, operation, tenant, cursor, limit + 1) do
      {window, remaining} = Enum.split(rows, limit)

      ids = authorized_claim_ids(window, declaration, tenant, context)
      next = if remaining != [], do: encode_cursor(List.last(window))
      {:ok, %Page{ids: ids, next: next}}
    else
      {:error, %Error{}} = error -> error
      %StoreResult{reason: reason} -> store_error(reason)
      {:error, %StoreResult{reason: reason}} -> store_error(reason)
      _invalid -> invalid_request()
    end
  end

  def run_pending(_input, _opts, _context), do: invalid_request()

  defp authorized_claim_ids(claims, declaration, tenant, context) do
    Enum.flat_map(claims, fn claim ->
      case Binding.authorize(claim.recovery_binding, declaration, tenant, context) do
        {:ok, _value} -> [claim.id]
        :forbidden -> []
      end
    end)
  end

  defp locate(input, action, ash_context) do
    action_info = Ash.Resource.Info.action(input.resource, action)

    with {:ok, target} <- action_target(input, action_info.type),
         {:ok, operation} <-
           Admission.operation_hash(%{resource: input.resource, action: action_info}),
         {:ok, tenant} <- Binding.tenant(input.to_tenant) do
      context = %{
        actor: ash_context.actor,
        tenant: ash_context.tenant,
        resource: input.resource,
        action: action
      }

      {:ok, target, operation, tenant, context}
    end
  end

  defp action_target(input, action_type) do
    Postgres.target(input.resource,
      action_type: action_type,
      tenant: input.to_tenant,
      data_layer_context: input.context[:data_layer]
    )
  end

  defp recover(target, protection, authorized, value, input, context) do
    options = ExternalRecovery.claim_lock_options(protection)
    lock_options = Keyword.put(options, :recovery?, true)

    with {:ok, granted} <- grant(target, authorized, options),
         %StoreResult{} = locked <- Postgres.lock_for_effect(target, granted, lock_options) do
      recover_locked(locked, target, protection, value, input, context)
    end
  end

  # rule:recovery-complete-without-grant
  defp grant(_target, %{state: :complete} = claim, _options), do: {:ok, claim}

  defp grant(target, authorized, options) do
    case Postgres.grant_recovery(target, authorized, options) do
      %StoreResult{status: status, transaction: :committed, claim: claim}
      when status in [:processing, :complete] ->
        {:ok, claim}

      %StoreResult{reason: reason} ->
        store_error(reason)
    end
  end

  defp recover_locked(
         %StoreResult{status: :complete_expired},
         _target,
         _protection,
         _value,
         _input,
         _context
       ),
       do: {:error, Error.new(:response_expired, "stored response has expired")}

  defp recover_locked(
         %StoreResult{status: :complete, claim: claim} = stored,
         target,
         protection,
         _value,
         input,
         _context
       ) do
    with {:ok, state} <-
           Admission.claim_recovery_state(
             input.resource,
             protection,
             target,
             input.to_tenant,
             claim
           ),
         :ok <- compatible_response(claim, state.contract),
         {:ok, response} <- Response.replay(stored, state.contract, []) do
      {:ok, result(claim, :finalized, response)}
    end
  end

  defp recover_locked(
         %StoreResult{status: :processing, claim: claim},
         target,
         protection,
         value,
         input,
         context
       ) do
    args = recovery_input(claim, value, input.resource, protection.action, nil)
    started = System.monotonic_time()

    # rule:recovery-peer-only
    case ExternalRecovery.safe_recover(protection.external_effect, claim.id, args, context) do
      {:ok, peer_result} ->
        completion =
          with {:ok, value} <- finalize(protection.recovery.context, peer_result, args, context),
               {:ok, state} <-
                 Admission.claim_recovery_state(
                   input.resource,
                   protection,
                   target,
                   input.to_tenant,
                   claim
                 ),
               :ok <- compatible_response(claim, state.contract),
               {:ok, response} <- Admission.complete(state, value) do
            {:ok, result(claim, :finalized, response)}
          end

        case completion do
          {:ok, _result} = success -> success
          {:error, %Error{} = reason} -> held(target, protection, claim, context, reason, started)
        end

      :absent ->
        case publish(target, protection, claim, context, :absent_proven, started) do
          :ok -> {:ok, result(claim, :absent_proven)}
          {:error, %Error{code: :outcome_unrecorded}} -> {:error, outcome_unknown()}
          {:error, _error} = error -> error
        end

      :unknown ->
        held(target, protection, claim, context, outcome_unknown(), started)
    end
  end

  defp recover_locked(
         %StoreResult{status: :failure, reason: reason},
         _target,
         _protection,
         _value,
         _input,
         _context
       ),
       do: store_error(reason)

  defp compatible_response(claim, contract) do
    # rule:recovery-response-binding
    if Binding.response_matches?(claim.recovery_binding, contract) do
      :ok
    else
      {:error, Error.new(:response_contract_mismatch, "admitted response contract has changed")}
    end
  end

  defp held(target, protection, claim, context, reason, started) do
    case publish(target, protection, claim, context, :held, started) do
      {:error, %Error{code: :store_invariant}} = error -> error
      _result -> {:error, reason}
    end
  end

  defp publish(target, protection, claim, context, outcome, started) do
    state = %{
      target: target,
      claim: claim,
      resource: context.resource,
      action: context.action,
      strategy: :idempotency
    }

    ExternalRecovery.record_outcome(state, protection, outcome, started)
  end

  defp finalize(callback, peer_result, args, context) do
    key = finalization_key(args.resource, args.action)
    Process.put(key, :finalizing)

    try do
      result = callback.finalize(peer_result, args, context)

      case {Process.get(key), result} do
        {:reentered, _result} -> store_error(:request_in_progress)
        {:finalizing, {:ok, _response} = success} -> success
        {:finalizing, _hold} -> {:error, outcome_unknown()}
      end
    rescue
      _exception -> finalize_error(key)
    catch
      _kind, _reason -> finalize_error(key)
    after
      Process.delete(key)
    end
  end

  defp finalize_error(key) do
    case Process.get(key) do
      :reentered -> store_error(:request_in_progress)
      _other -> {:error, outcome_unknown()}
    end
  end

  defp guard_mode(:recover, resource, action), do: guard_finalization(resource, action)
  defp guard_mode(:state, _resource, _action), do: :ok
  defp guard_mode(_mode, _resource, _action), do: invalid_request()

  @doc false
  def guard_finalization(resource, action) do
    key = finalization_key(resource, action)

    # rule:recovery-finalize-reentry
    if Process.get(key) do
      Process.put(key, :reentered)
      store_error(:request_in_progress)
    else
      :ok
    end
  end

  defp finalization_key(resource, action), do: {__MODULE__, :finalizing, resource, action}

  @doc false
  def recovery_input(claim, value, resource, action, subject) do
    %RecoveryInput{
      claim_id: claim.id,
      attempt: claim.effect_attempt,
      admitted_at: claim.admitted_at,
      binding: value,
      resource: resource,
      action: action,
      subject: subject
    }
  end

  defp result(claim, state, response \\ nil) do
    %Result{claim_id: claim.id, state: state, attempt: claim.effect_attempt, response: response}
  end

  defp encode_cursor(claim),
    do: Base.url_encode64(claim.recovery_binding.digest, padding: false)

  defp decode_cursor(nil), do: {:ok, nil}

  defp decode_cursor(cursor) when byte_size(cursor) == 43 do
    case Base.url_decode64(cursor, padding: false) do
      {:ok, <<digest::binary-size(32)>>} -> {:ok, digest}
      _invalid -> invalid_request()
    end
  end

  defp decode_cursor(_cursor), do: invalid_request()

  defp store_error(:claim_not_found), do: not_found()

  defp store_error(reason) when reason in [:lock_timeout, :request_in_progress],
    do: {:error, Error.new(:request_in_progress, "a request for this key is already processing")}

  defp store_error(reason),
    do: {:error, Error.new(reason || :store_failure, "claim recovery store failed")}

  defp not_found, do: {:error, Error.new(:claim_not_found, "claim not found")}

  defp invalid_request,
    do: {:error, Error.new(:invalid_request, "claim recovery request is invalid")}

  defp outcome_unknown, do: Error.new(:outcome_unknown, "external effect outcome is unknown")
end
