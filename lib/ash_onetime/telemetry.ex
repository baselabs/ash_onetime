# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Telemetry do
  @moduledoc """
  Emits the closed, value-free telemetry surface for keyed-effect admission.

  ## Out-of-the-box metrics attachment

  The library emits events but does NOT attach a handler — a fresh application sees nothing
  until it attaches one. Call `attach/0` (or `attach/1` with options) from your application
  startup (e.g. your `start/2` callback's supervised children, after the repo is started) to
  attach the default handler. The handler is a pure router: it re-emits every closed event —
  the 12 admission/business events and the `:uncertain_exception` diagnosis event — as a
  downstream `[:ash_onetime, event, :metric]` event carrying the same atoms-only metadata and
  a normalized `:count` or `:duration` measurement. It does NOT depend on `telemetry_metrics`;
  attach your own `Telemetry.Metrics` reporter or custom aggregator to the `:metric` stream —
  `documentation/topics/operations/telemetry.md` carries the runnable example.

      # in your application startup, once per VM
      AshOnetime.Telemetry.attach()
  """

  alias AshOnetime.Error

  @strategies [:idempotency, :one_time_nonce]
  @classes %{
    admission: [:admitted, :rejected, :failed],
    conflict: [:complete, :processing, :nonce_used, :malformed],
    replay: [:returned, :rejected],
    fingerprint_mismatch: [:rejected],
    verification: [:verified, :rejected, :timeout],
    encoding: [:stored, :rejected, :rollback, :failed],
    cache: [
      :hit,
      :miss,
      :stale,
      :corrupt,
      :failure,
      :timeout,
      :stored,
      :expired,
      :oversized,
      :disabled
    ],
    # rule:partitions-created-telemetry
    # rule:responses-expired-telemetry
    cleanup: [
      :responses_expired,
      :claims_deleted,
      :partitions_dropped,
      :partitions_created,
      :partitions_kept
    ],
    reap: [:claims_reaped],
    external_recovery: [
      :processing_committed,
      :execute_succeeded,
      :recover_succeeded,
      :absence_proven,
      :outcome_unknown,
      # rule:outcome-unrecorded-telemetry
      :outcome_unrecorded,
      :external_effect_unavailable,
      :finalize_locked,
      :replayed
    ],
    store_uncertainty: [:sent, :unknown, :disconnected, :lock_timeout, :worker_timeout],
    untracked_execution: [:checkout_unavailable]
  }

  # Events that carry :duration — summarized as a distribution/summary. The rest carry :count
  # (always 1) and are counted.
  @duration_events [:admission, :replay, :verification, :encoding, :external_recovery]

  defp events, do: Map.keys(@classes)

  @doc """
  Emits `[:ash_onetime, :admission]` with `:duration` and `result_class` in
  `[:admitted, :rejected, :failed]`. The classified outcome of an admission attempt.
  """
  @spec admission(non_neg_integer(), atom(), module(), atom(), atom()) ::
          :ok | {:error, Error.t()}
  def admission(duration, strategy, resource, action, result_class),
    do: emit(:admission, %{duration: duration}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :conflict]` with `result_class` in
  `[:complete, :processing, :nonce_used, :malformed]`. A collision on an in-flight or
  completed claim under the same logical key.
  """
  @spec conflict(atom(), module(), atom(), atom()) :: :ok | {:error, Error.t()}
  def conflict(strategy, resource, action, result_class),
    do: emit(:conflict, %{count: 1}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :replay]` with `:duration` and `result_class` in
  `[:returned, :rejected]`. The replayed-vs-rejected decision on a stored response.
  """
  @spec replay(non_neg_integer(), atom(), module(), atom(), atom()) ::
          :ok | {:error, Error.t()}
  def replay(duration, strategy, resource, action, result_class),
    do: emit(:replay, %{duration: duration}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :fingerprint_mismatch]` with `result_class: :rejected`. A stored
  response whose fingerprint does not match the incoming request is rejected (no replay).
  """
  @spec fingerprint_mismatch(atom(), module(), atom()) :: :ok | {:error, Error.t()}
  def fingerprint_mismatch(strategy, resource, action),
    do:
      emit(
        :fingerprint_mismatch,
        %{count: 1},
        strategy,
        resource,
        action,
        :rejected
      )

  @doc """
  Emits `[:ash_onetime, :verification]` with `:duration` and `result_class` in
  `[:verified, :rejected, :timeout]`. The outcome of a token/proof verification.
  """
  @spec verification(non_neg_integer(), atom(), module(), atom(), atom()) ::
          :ok | {:error, Error.t()}
  def verification(duration, strategy, resource, action, result_class),
    do: emit(:verification, %{duration: duration}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :encoding]` with `:duration` and `result_class` in
  `[:stored, :rejected, :rollback, :failed]`. The outcome of encoding a response payload
  for storage/replay.
  """
  @spec encoding(non_neg_integer(), atom(), module(), atom(), atom()) ::
          :ok | {:error, Error.t()}
  def encoding(duration, strategy, resource, action, result_class),
    do: emit(:encoding, %{duration: duration}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :cache]` with `result_class` in
  `[:hit, :miss, :stale, :corrupt, :failure, :timeout, :stored, :expired, :oversized, :disabled]`.
  The optional completed-response cache outcome for an idempotency admission.
  """
  @spec cache(atom(), module(), atom(), atom()) :: :ok | {:error, Error.t()}
  def cache(strategy, resource, action, result_class),
    do: emit(:cache, %{count: 1}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :cleanup]` with `:count` and `result_class` in
  `[:responses_expired, :claims_deleted, :partitions_dropped, :partitions_created,
  :partitions_kept]`. `:responses_expired` counts response payloads expired at their
  response deadline; claim cleanup follows the claim's separate retention deadline.
  A bounded cleanup run emits these counts. `:partitions_kept` fires only when at least one past partition
  was kept by refusal (non-owner driver, DDL block, lock contention, not a plain child) — the visible
  signal that pruning is not happening. Its count is the sum of
  `payload_partitions_refused` values; ordinary occupied partitions emit no event.
  Refusal reasons are returned in the cleanup counts map, not telemetry metadata.
  """
  @spec cleanup(atom(), module(), atom(), non_neg_integer(), atom()) ::
          :ok | {:error, Error.t()}
  def cleanup(strategy, resource, action, count, result_class),
    do: emit(:cleanup, %{count: count}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :reap]` with `:count` and `result_class: :claims_reaped`. The count
  of abandoned `processing` recovery points reaped by a bounded reaper run.
  """
  @spec reap(atom(), module(), atom(), non_neg_integer(), atom()) ::
          :ok | {:error, Error.t()}
  def reap(strategy, resource, action, count, result_class),
    do: emit(:reap, %{count: count}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :external_recovery]` with `:duration` and `result_class` in
  `[:processing_committed, :execute_succeeded, :recover_succeeded, :absence_proven,
  :outcome_unknown, :outcome_unrecorded, :external_effect_unavailable, :finalize_locked,
  :replayed]`. The stage outcomes of the committed external-effect recovery protocol.
  `:outcome_unrecorded` means the independent outcome write could not be confirmed.
  The external recovery point remains protected for a later recovery attempt.
  """
  @spec external_recovery(non_neg_integer(), atom(), module(), atom(), atom()) ::
          :ok | {:error, Error.t()}
  def external_recovery(duration, strategy, resource, action, result_class),
    do: emit(:external_recovery, %{duration: duration}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :store_uncertainty]` with `result_class` in
  `[:sent, :unknown, :disconnected, :lock_timeout, :worker_timeout]`. The authoritative-state-
  unavailable conditions on the committed-claim path; all fail closed (see operations.md).
  """
  @spec store_uncertainty(atom(), module(), atom(), atom()) :: :ok | {:error, Error.t()}
  def store_uncertainty(strategy, resource, action, result_class),
    do: emit(:store_uncertainty, %{count: 1}, strategy, resource, action, result_class)

  @doc """
  Emits `[:ash_onetime, :uncertain_exception]` — a store-internal exception (a raise inside a
  committed-claim transaction) before it is collapsed to `:dispatched_unknown`. This is a
  diagnosis surface, NOT an admission/business event: it bypasses `emit/6` (which is shaped for
  admission events with strategy/resource/action/result_class and validates a result-class
  allowlist) and calls `:telemetry.execute/3` directly with a `%{strategy:, phase:, exception:}`
  metadata map. The `exception` is the exception STRUCT MODULE (e.g. `Postgrex.Error`), not the
  full struct — to avoid leaking request material that may be embedded in an exception message.

  The closed metadata shape is validated, not conventional: `strategy` must be one of the two
  strategies and `opts` must carry exactly `:phase` and `:exception`, both atoms — anything else
  (extra keys, non-atom values) returns `{:error, :telemetry_invalid}` without emitting. This is
  what keeps the value-free guarantee true for every downstream consumer, direct subscribers
  and the default `:metric` router alike: an atom cannot carry request material.

  A fresh application sees nothing unless it attaches a handler (the lib's telemetry-only
  posture). Consumers wanting store-transaction diagnosis attach to this event.
  """
  @spec uncertain_exception(atom(), keyword()) :: :ok | {:error, Error.t()}
  def uncertain_exception(strategy, opts) when is_atom(strategy) and is_list(opts) do
    case validate_diagnosis(strategy, opts) do
      :ok ->
        metadata = opts |> Map.new() |> Map.put(:strategy, strategy)
        :telemetry.execute([:ash_onetime, :uncertain_exception], %{count: 1}, metadata)
        :ok

      :error ->
        {:error, Error.new(:telemetry_invalid, "telemetry emission is invalid")}
    end
  rescue
    _exception -> :ok
  end

  @doc """
  Emits `[:ash_onetime, :untracked_execution]` with `result_class: :checkout_unavailable`.
  An idempotent action executed without a stored admission after a checkout failure — correct
  by design but worth visibility (the optional `:execute_untracked` path).
  """
  @spec untracked_execution(atom(), module(), atom()) :: :ok | {:error, Error.t()}
  def untracked_execution(strategy, resource, action),
    do:
      emit(
        :untracked_execution,
        %{count: 1},
        strategy,
        resource,
        action,
        :checkout_unavailable
      )

  defp emit(event, measurements, strategy, resource, action, result_class) do
    with :ok <- validate_context(strategy, resource, action),
         true <- result_class in Map.fetch!(@classes, event),
         :ok <- validate_measurements(event, measurements) do
      # rule:telemetry-exception
      # rule:telemetry-fingerprint
      # rule:telemetry-key
      # rule:telemetry-key_hash
      # rule:telemetry-payload
      # rule:telemetry-resolver_id
      # rule:telemetry-response
      # rule:telemetry-scope
      # rule:telemetry-scope_hash
      # rule:telemetry-secret
      # rule:telemetry-signature
      # rule:telemetry-store_result
      # rule:telemetry-token
      # rule:telemetry-verifier_id
      metadata = %{
        strategy: strategy,
        resource: resource,
        action: action,
        result_class: result_class
      }

      # -- end-rule:telemetry-resolver_id
      # -- end-rule:telemetry-store_result
      # -- end-rule:telemetry-key_hash
      # -- end-rule:telemetry-scope_hash
      # -- end-rule:telemetry-fingerprint
      # -- end-rule:telemetry-exception
      # -- end-rule:telemetry-payload
      # -- end-rule:telemetry-signature
      # -- end-rule:telemetry-response
      # -- end-rule:telemetry-secret
      # -- end-rule:telemetry-key
      :telemetry.execute([:ash_onetime, event], measurements, metadata)
      :ok
    else
      _invalid -> {:error, Error.new(:telemetry_invalid, "telemetry emission is invalid")}
    end
  rescue
    _exception -> {:error, Error.new(:telemetry_invalid, "telemetry emission is invalid")}
  catch
    _kind, _reason -> {:error, Error.new(:telemetry_invalid, "telemetry emission is invalid")}
  end

  defp validate_context(strategy, resource, action) do
    if strategy in @strategies and is_atom(resource) and is_atom(action) do
      :ok
    else
      :error
    end
  end

  # The diagnosis event's closed shape: exactly :phase and :exception, both atoms, no
  # duplicates. Atoms cannot carry request material, so this is the value-free guarantee
  # for the one event that bypasses emit/6 — it holds for direct subscribers and the
  # default :metric router alike.
  defp validate_diagnosis(strategy, opts) do
    keys = opts |> Keyword.keys() |> MapSet.new()

    if strategy in @strategies and length(opts) == 2 and
         MapSet.equal?(keys, MapSet.new([:phase, :exception])) and
         is_atom(Keyword.get(opts, :phase)) and is_atom(Keyword.get(opts, :exception)) do
      :ok
    else
      :error
    end
  end

  defp validate_measurements(event, %{duration: duration})
       when event in [:admission, :replay, :verification, :encoding, :external_recovery] and
              is_integer(duration) and duration >= 0,
       do: :ok

  defp validate_measurements(event, %{count: count})
       when event in [:cleanup, :reap] and is_integer(count) and count >= 0,
       do: :ok

  defp validate_measurements(event, %{count: 1})
       when event in [
              :conflict,
              :fingerprint_mismatch,
              :cache,
              :store_uncertainty,
              :untracked_execution
            ],
       do: :ok

  defp validate_measurements(_event, _measurements), do: :error

  # ---------------------------------------------------------------------------
  # Out-of-the-box metrics attachment
  # ---------------------------------------------------------------------------

  @default_handler_id "ash-onetime-default-metrics"

  @doc """
  The unique id used to attach the default metrics handler.

  Without an argument the id is the constant `"ash-onetime-default-metrics"`. When a name
  is provided the id is suffixed with the inspected name, which allows multiple scoped
  handlers (e.g. one per OTP node in a multi-node setup) to coexist.
  """
  @spec handler_id(term()) :: binary()
  def handler_id(name \\ nil)
  def handler_id(nil), do: @default_handler_id
  def handler_id(name), do: "#{@default_handler_id}-#{inspect(name)}"

  @doc """
  Attaches the default metrics handler to the closed `[:ash_onetime, *]` event surface —
  all 13 events, no silent drops: the 12 admission/business events and the
  `:uncertain_exception` diagnosis event (its `%{strategy:, phase:, exception:}` metadata
  forwards unchanged, normalized to `count: 1`).

  The handler re-emits each event as a downstream `[:ash_onetime, event, :metric]` event
  carrying the same atoms-only metadata and a normalized `:count` or `:duration` measurement.
  This gives a consumer a single attach point to consume via their own `Telemetry.Metrics`
  reporter or custom aggregation, without hand-rolling the event list and the count/duration
  split.

  The handler is a pure router — it adds no state and emits nothing the upstream validator did
  not already permit, so the value-free guarantee is preserved. It does NOT depend on
  `telemetry_metrics`; a consumer running a `Telemetry.Metrics` reporter declares the metric
  definitions in their own `MyApp.Telemetry` (see the `documentation/topics/operations/telemetry.md` runnable
  example for the canonical counter/summary definitions).

  Idempotent per `name` — safe to call once at boot; a second attach with the same name
  returns `{:error, :already_exists}` without detaching the first.

  ## Options

    * `:name` — scope the handler to a unique id (default `nil`, one handler per VM). Use a
      distinct name to attach alongside another consumer's handler.

  ## Examples

      # once at boot, in your app's start/2 after the repo starts
      AshOnetime.Telemetry.attach()

      # attach a second, separately-scoped handler
      AshOnetime.Telemetry.attach(name: :edge)

  """
  @spec attach(keyword()) :: :ok | {:error, :already_exists}
  def attach(opts \\ []) do
    name = Keyword.get(opts, :name)

    # The full closed surface: the admission/business events derived from @classes plus the
    # :uncertain_exception diagnosis event, which bypasses emit/6 and has no @classes key.
    event_names = for event <- [:uncertain_exception | events()], do: [:ash_onetime, event]

    :telemetry.attach_many(
      handler_id(name),
      event_names,
      &__MODULE__.handle_event/4,
      opts
    )
  end

  @doc """
  Undoes `attach/1` by detaching the handler.

  Pass the same `:name` used when attaching to detach a scoped handler.

  ## Examples

      :ok = AshOnetime.Telemetry.attach()
      :ok = AshOnetime.Telemetry.detach()

      :ok = AshOnetime.Telemetry.attach(name: :edge)
      :ok = AshOnetime.Telemetry.detach(name: :edge)

  """
  @spec detach(keyword()) :: :ok | {:error, :not_found}
  def detach(opts \\ []) do
    name = Keyword.get(opts, :name)
    :telemetry.detach(handler_id(name))
  end

  @doc false
  @spec handle_event([atom()], map(), map(), keyword()) :: :ok
  def handle_event([:ash_onetime, event], measurements, metadata, _opts) do
    # Route each event to [:ash_onetime, event, :metric].
    # Keep the validated atoms-only metadata unchanged.
    # Normalize measurements to count or duration.
    # Consumers attach their own aggregators to the metric events.
    measurement =
      if event in @duration_events do
        %{duration: Map.get(measurements, :duration, 0)}
      else
        %{count: Map.get(measurements, :count, 1)}
      end

    :telemetry.execute([:ash_onetime, event, :metric], measurement, metadata)
    :ok
  end
end
