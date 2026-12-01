# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.Scenarios do
  alias AshOnetime.Cache.Ets
  alias AshOnetime.Resource.Info, as: OnetimeInfo
  alias AshOnetime.Store.Postgres
  alias AshOnetime.Test.ExitBoundary
  alias AshOnetime.Test.ExitBoundary.Codec
  alias AshOnetime.Test.ExitBoundary.Consumer
  alias AshOnetime.Test.ExitBoundary.External
  alias AshOnetime.Test.ExitBoundary.FailureTwins
  alias AshOnetime.Test.ExitBoundary.Faults
  alias AshOnetime.Test.ExitBoundary.Historical
  alias AshOnetime.Test.ExitBoundary.Hold
  alias AshOnetime.Test.ExitBoundary.Hooks
  alias AshOnetime.Test.ExitBoundary.Pair
  alias AshOnetime.Test.ExitBoundary.Persisted
  alias AshOnetime.Test.ExitBoundary.Producer
  alias AshOnetime.Test.ExitBoundary.Readback
  alias AshOnetime.Test.ExitBoundary.Recorder
  alias AshOnetime.Test.ExitBoundary.References
  alias AshOnetime.Test.ExitBoundary.Registry
  alias AshOnetime.Test.ExitBoundary.ResponseClassifier
  alias AshOnetime.Test.ExitBoundary.Returned
  alias AshOnetime.Test.ExitBoundary.ReturnedExternal
  alias AshOnetime.Test.ExitBoundary.Withheld
  alias AshOnetime.Test.Repo
  alias Ecto.Adapters.SQL
  @moduledoc false

  @routes [
    %{action: :issue, type: :create, input: %{amount: 7}, record: false},
    %{action: :rotate, type: :update, input: %{amount: 7}, record: true},
    %{action: :revoke, type: :destroy, input: %{}, record: true},
    %{action: :retire, type: :destroy, input: %{}, record: true},
    %{action: :mint, type: :action, input: %{value: 7}, record: false}
  ]
  @callbacks [Codec, Consumer, Hold, Recorder, ResponseClassifier, AshOnetime.Test.ExternalPeer]
  @external %{
    issue: :external_issue,
    rotate: :external_rotate,
    revoke: :external_revoke,
    retire: :external_retire,
    mint: :external_mint
  }

  def rows do
    for route <- @routes, external? <- [false, true], path <- paths(external?) do
      route
      |> Map.merge(path)
      |> Map.put(:external?, external?)
      |> Map.put(:action, route_action(route.action, external?))
      |> Map.put(:key, "bound-twin")
    end
  end

  defp route_action(action, true), do: @external[action]
  defp route_action(action, false), do: action

  defp paths(external?) do
    common = [
      %{branch: :execute, fault: nil},
      %{branch: :replay, fault: nil},
      %{branch: :failure, fault: :classify_reject},
      %{branch: :failure, fault: :classify_rollback},
      %{branch: :failure, fault: :codec_encode},
      %{branch: :failure, fault: :codec_decode},
      %{branch: :failure, fault: :hold_invalid},
      %{branch: :failure, fault: :store_completion},
      %{branch: :transaction, fault: :commit},
      %{branch: :transaction, fault: :rollback},
      %{branch: :consumer_failure, fault: :after_raise},
      %{branch: :consumer_failure, fault: :after_exit},
      %{branch: :consumer_failure, fault: :after_throw},
      %{branch: :direct, fault: nil}
    ]

    if external? do
      common ++
        [
          %{branch: :recovered, fault: nil},
          %{branch: :recovery_absent, fault: nil},
          %{branch: :finalize_replay, fault: :finalize_replay},
          %{branch: :unknown, fault: :execute_unknown}
        ]
    else
      common ++
        for fault <- [:producer_raise, :producer_error, :producer_contract],
            do: %{branch: :producer_failure, fault: fault}
    end
  end

  def observe(row, values, context) do
    eligibility = checkpoint_eligibility(row)

    # The same fixture installation is reset between sides. SQL identifiers therefore
    # compare literally; tenant names never need a string substitution rule. The
    # twin is non-delivery Ash plus the registry's declared allocation checkpoint.
    {run, twin} =
      if Map.get(context, :run_first?, false) do
        run = row |> side(values, Withheld, context, eligibility) |> Readback.prepare()
        between(context, run)
        {run, side(row, values, Returned, context, eligibility)}
      else
        twin = side(row, values, Returned, context, eligibility)
        between(context, twin)
        run = row |> side(values, Withheld, context, eligibility) |> Readback.prepare()
        {run, twin}
      end

    %{run: run, twin: twin, row: row}
  end

  defp checkpoint_eligibility(row) do
    prior =
      cond do
        row.branch == :replay or row.fault == :codec_decode ->
          Registry.allocation_checkpoint?(%{row | branch: :execute, fault: nil})

        row.branch in [:recovered, :recovery_absent] ->
          point = if row.branch == :recovered, do: :after_execute, else: :before_execute
          Registry.allocation_checkpoint?(%{row | branch: :interrupted, fault: point})

        true ->
          nil
      end

    {Registry.allocation_checkpoint?(row), prior}
  end

  defp between(context, side) do
    if callback = Map.get(context, :between_sides), do: callback.(side)
  end

  defp side(row, values, resource, context, {allocation_checkpoint?, prior_checkpoint?}) do
    reset!(context.prefix)

    path =
      struct!(
        Pair.Path,
        Map.take(row, [:action, :type, :input, :record, :key, :external?, :opts])
      )

    record = seed_record(row, resource, context.prefix)

    prior = prior(row, values, resource, path, record, context, prior_checkpoint?)
    if row.fault == :store_completion, do: completion_fault!(context.prefix, :install)

    try do
      before = Persisted.snapshot(context.prefix, Repo.get_dynamic_repo())
      protection = OnetimeInfo.protection(resource, row.action)
      operation_reference = Map.fetch!(context.operation_references, {resource, row.action})
      protection_reference = References.protection(resource, row.action)
      contract_reference = References.contract(resource, row.action, context.prefix)
      hooks = Hooks.reference(resource, row.action, row.type)
      canonical = Hooks.reference(Returned, row.action, row.type)
      historical = Historical.capture(context.prefix)
      prepared = prepare_subject(row, resource, context, path, record)
      fixture_bindings = fixture_bindings(prepared)

      input = %{
        resource: resource,
        prefix: context.prefix,
        row: row,
        path: path,
        record: record,
        allocation_checkpoint?: allocation_checkpoint?
      }

      setup = fn -> setup_observation(input, context, values, prepared) end

      host = if row.external?, do: [External, ReturnedExternal], else: [Producer]

      run =
        ExitBoundary.observe(setup, &invoke/1, %{
          host: host,
          callbacks: @callbacks,
          include_pure?: Map.get(context, :include_pure?, false),
          compare_pure?: Map.get(context, :compare_pure?, false)
        })

      if row.fault == :store_completion, do: completion_fault_observed!(run, resource)

      %{
        run: run,
        delta:
          Persisted.delta(before, Persisted.snapshot(context.prefix, Repo.get_dynamic_repo())),
        resource: resource,
        row: row,
        allocation_checkpoint?: allocation_checkpoint?,
        values: values,
        protection: protection,
        prior: prior,
        hooks: hooks,
        operation_reference: operation_reference,
        hook_frames: FailureTwins.side_frames(hooks, canonical, row, resource),
        prefix: context.prefix,
        historical: historical,
        before: before,
        fixture_bindings: fixture_bindings,
        prepared_subject: prepared_result(prepared),
        setup_events: prepared_events(prepared),
        protection_reference: protection_reference,
        contract_reference: contract_reference
      }
    after
      if row.fault == :store_completion, do: completion_fault!(context.prefix, :remove)
    end
  end

  defp seed_record(%{record: true}, resource, prefix) do
    resource
    |> Ash.Changeset.for_create(:seed, %{amount: 1}, tenant: prefix)
    |> Ash.Changeset.force_change_attribute(:id, "00000000-0000-4000-8000-000000000007")
    |> Ash.create!()
  end

  defp seed_record(_row, _resource, _prefix), do: nil

  defp setup_observation(input, context, values, prepared) do
    Repo.put_dynamic_repo(context.repo)
    Faults.put_peer(context.peer)
    Process.put({Faults, :canaries}, nil)
    if input.resource == Withheld, do: Faults.plant(values.short, values.long)
    Faults.put(input.row.fault)

    if prepared, do: Map.put(input, :built, prepared.result), else: input
  end

  defp prepared_result(nil), do: nil
  defp prepared_result(prepared), do: prepared.result
  defp prepared_events(nil), do: []
  defp prepared_events(prepared), do: prepared.events

  defp prepare_subject(%{branch: branch} = row, resource, context, path, record)
       when branch in [:transaction, :direct] do
    ExitBoundary.observe(
      fn ->
        Repo.put_dynamic_repo(context.repo)
        Faults.put_peer(context.peer)
        Faults.put(row.fault)
        %{resource: resource, prefix: context.prefix, row: row, path: path, record: record}
      end,
      &subject/1,
      %{host: [], callbacks: @callbacks}
    )
  end

  defp prepare_subject(_, _, _, _, _), do: nil

  defp fixture_bindings(nil), do: %{}

  defp fixture_bindings(prepared) do
    for %{event: {_, :return_from, {:erlang, :make_ref, 0}, cell}, stack: stack} <-
          prepared.events,
        {AshOnetime.Delivery, :put_cell, 1} in stack,
        into: %{},
        do: {:cell, cell}
  end

  def invoke(%{row: %{branch: :transaction} = row, resource: resource} = input) do
    Repo.transaction(fn ->
      Process.info(self(), :current_stacktrace)

      if resource == Withheld do
        AshOnetime.deliver(input.built)
      end

      if row.fault == :rollback, do: Repo.rollback(:ended), else: :ended
    end)
  end

  def invoke(input) do
    built =
      case Map.fetch(input, :built) do
        {:ok, built} -> built
        :error -> subject(input)
      end

    result =
      Pair.run_call(
        input.resource,
        %{input.path | call: if(input.row.branch == :direct, do: :direct, else: :deliver)},
        built
      )

    if input.resource == Returned and input.allocation_checkpoint?, do: allocation_checkpoint()

    if Map.get(input.row, :release_hold?, false) do
      target = Postgres.for_repo(Repo, input.prefix)

      {:ok, {:ok, 1}} =
        Repo.transaction(fn ->
          AshOnetime.Transaction.release(Repo,
            prefix: input.prefix,
            partition: target.logical_partition,
            reference: "boundary-hold"
          )
        end)

      columns = Enum.join(Registry.database_statements().claim.columns, ", ")

      SQL.query!(
        Repo.get_dynamic_repo(),
        ~s[SELECT #{columns} FROM "#{input.prefix}".ash_onetime_idempotency_claims],
        []
      )
    end

    if input.row.external? do
      SQL.query!(Repo.get_dynamic_repo(), outcome_probe_sql(input.prefix), [])
    end

    result
  end

  # Observe the committed statement-clock result without changing production SQL.
  # This read runs identically on both sides after the declared checkpoint and
  # fixture release. Every field remains in the whole observation.
  def outcome_probe_sql(prefix) do
    ~s[SELECT claim_id, attempt, outcome, recorded_at, (to_jsonb(o)->>'operation_hash')::bytea AS operation_hash, to_jsonb(o)->>'logical_partition' AS logical_partition FROM "#{prefix}"."ash_onetime_effect_outcomes" o ORDER BY claim_id, attempt]
  end

  # The counterfactual's sole allocation effect. The callback is a literal,
  # value-free operation; eligibility is decided before the caller is observed.
  def allocation_checkpoint, do: Repo.checkout(fn -> :allocation_checkpoint end)

  defp subject(input) do
    built = Pair.subject(input.path, input.resource, input.prefix, input.record)

    if input.row.branch in [:producer_failure, :direct] do
      error = FailureTwins.error(input.row.branch)
      FailureTwins.install(built, input.row, error)
    else
      built
    end
  end

  defp prior(row, values, resource, path, record, context, eligibility) do
    cond do
      row.branch == :replay or row.fault == :codec_decode ->
        # The first call is itself observed. Identities and database values in a
        # replay are carried forward from that call, never inferred from its row.
        side(%{row | branch: :execute, fault: nil}, values, resource, context, {eligibility, nil})

      row.branch in [:recovered, :recovery_absent] ->
        interrupted(row, values, resource, path, record, context, eligibility)

      true ->
        nil
    end
  end

  defp interrupted(row, values, resource, path, record, context, allocation_checkpoint?) do
    before = Persisted.snapshot(context.prefix, Repo.get_dynamic_repo())
    historical = Historical.capture(context.prefix)
    point = if row.branch == :recovered, do: :after_execute, else: :before_execute
    prior_row = %{row | branch: :interrupted, fault: point}

    run =
      ExitBoundary.observe(
        fn ->
          prepare_worker(context)
          if resource == Withheld, do: Faults.plant(values.short, values.long)
          Faults.put({:interrupt, point})
          %{resource: resource, prefix: context.prefix, path: path, record: record}
        end,
        fn input ->
          result =
            Pair.run_call(
              input.resource,
              input.path,
              Pair.subject(input.path, input.resource, input.prefix, input.record)
            )

          SQL.query!(Repo.get_dynamic_repo(), outcome_probe_sql(input.prefix), [])
          result
        end,
        %{host: [External, ReturnedExternal], callbacks: @callbacks}
      )

    hooks = Hooks.reference(resource, row.action, row.type)

    %{
      run: run,
      resource: resource,
      row: prior_row,
      allocation_checkpoint?: allocation_checkpoint?,
      values: values,
      prefix: context.prefix,
      historical: historical,
      before: before,
      prior: nil,
      delta: Persisted.delta(before, Persisted.snapshot(context.prefix, Repo.get_dynamic_repo())),
      protection: OnetimeInfo.protection(resource, row.action),
      operation_reference: Map.fetch!(context.operation_references, {resource, row.action}),
      protection_reference: References.protection(resource, row.action),
      contract_reference: References.contract(resource, row.action, context.prefix),
      hooks: hooks,
      hook_frames: Hooks.frames(hooks, Hooks.reference(Returned, row.action, row.type)),
      fixture_bindings: %{},
      setup_events: []
    }
  end

  defp prepare_worker(context) do
    Repo.put_dynamic_repo(context.repo)
    Faults.put_peer(context.peer)
    Faults.put(nil)
  end

  def reset!(prefix) do
    %{rows: tables} =
      SQL.query!(
        Repo.get_dynamic_repo(),
        "SELECT tablename FROM pg_tables t WHERE schemaname = $1 AND NOT EXISTS (SELECT 1 FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relname = t.tablename AND n.nspname = t.schemaname)",
        [prefix]
      )

    names = Enum.map_join(tables, ", ", fn [name] -> ~s("#{prefix}"."#{name}") end)

    if names != "",
      do:
        SQL.query!(
          Repo.get_dynamic_repo(),
          "TRUNCATE " <> names <> " RESTART IDENTITY CASCADE",
          []
        )

    if :ets.whereis(AshOnetime.Cache.Ets) != :undefined do
      for {key, _, _} <- :ets.tab2list(Ets), do: Ets.delete(key)
    end
  end

  # The joined caller read needs the payload relation before the peer runs.
  # Keep that read available and make the completion's real INSERT fail.
  defp completion_fault!(prefix, operation) do
    statements =
      case operation do
        :install ->
          [
            ~s[CREATE FUNCTION "#{prefix}".ash_onetime_boundary_completion_failure() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'boundary completion failure' USING ERRCODE = '23514'; END; $$],
            ~s[CREATE TRIGGER ash_onetime_boundary_completion_failure BEFORE INSERT ON "#{prefix}".ash_onetime_response_payloads FOR EACH ROW EXECUTE FUNCTION "#{prefix}".ash_onetime_boundary_completion_failure()]
          ]

        :remove ->
          [
            ~s[DROP TRIGGER ash_onetime_boundary_completion_failure ON "#{prefix}".ash_onetime_response_payloads],
            ~s[DROP FUNCTION "#{prefix}".ash_onetime_boundary_completion_failure()]
          ]
      end

    {:ok, :ok} =
      Repo.transaction(fn ->
        Enum.each(statements, &SQL.query!(Repo.get_dynamic_repo(), &1, []))
      end)
  end

  defp completion_fault_observed!(run, resource) do
    insert =
      Enum.find_index(run.events, fn
        %{event: {_, :call, {AshOnetime.Store.Postgres, :insert_payload, _}}} -> true
        _ -> false
      end)

    failure =
      Enum.find_index(run.events, fn
        %{
          event:
            {_, :return_from, {Postgrex, :query, 4},
             {:error,
              %Postgrex.Error{
                postgres: %{pg_code: "23514", message: "boundary completion failure"}
              }}}
        } ->
          true

        _ ->
          false
      end)

    unless is_integer(insert) and is_integer(failure) and insert < failure,
      do: raise("completion fault did not fail the real payload INSERT")

    if resource == Withheld do
      seal =
        Enum.find_index(run.events, fn
          %{event: {_, :return_from, {AshOnetime.Delivery, :seal, 2}, :ok}} -> true
          _ -> false
        end)

      unless is_integer(seal) and seal < insert,
        do: raise("completion fault ran before the delivery seal")
    end
  end
end
