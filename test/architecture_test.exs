# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.ArchitectureTest do
  use ExUnit.Case, async: true

  @production_modules [
    AshOnetime,
    AshOnetime.Admission,
    AshOnetime.Admission.State,
    AshOnetime.Application,
    AshOnetime.Callback,
    AshOnetime.Boundary,
    AshOnetime.Boundary.Change,
    AshOnetime.Boundary.Change.Opts,
    AshOnetime.Boundary.Query,
    AshOnetime.Cache,
    AshOnetime.Cache.Config,
    AshOnetime.Cache.Entry,
    AshOnetime.Cache.Ets,
    AshOnetime.Cache.None,
    AshOnetime.Canonical,
    AshOnetime.Canonical.Decoder,
    AshOnetime.Change,
    AshOnetime.Change.Opts,
    AshOnetime.Changes.ReleaseHold,
    AshOnetime.Changes.ReleaseHold.Opts,
    AshOnetime.Clock,
    AshOnetime.Codec,
    AshOnetime.Codec.ActionResult,
    AshOnetime.Codec.JSON,
    AshOnetime.Codec.Resource,
    AshOnetime.Delivery,
    AshOnetime.Delivery.Envelope,
    AshOnetime.Error,
    AshOnetime.Error.Catalog,
    AshOnetime.ExternalEffect,
    AshOnetime.ExternalRecovery,
    AshOnetime.Fingerprint,
    AshOnetime.GenericAction,
    AshOnetime.GenericAction.Opts,
    AshOnetime.Hold,
    AshOnetime.KeyCustody,
    AshOnetime.KeyCustody.Conformance,
    AshOnetime.KeyCustody.Local,
    AshOnetime.KeyCustody.Local.Material,
    AshOnetime.KeySource,
    AshOnetime.Install,
    AshOnetime.Install.Dsl,
    AshOnetime.Install.Dsl.Install.Options,
    AshOnetime.Install.Dsl.Maintenance.Options,
    AshOnetime.Install.Server,
    AshOnetime.Maintenance,
    AshOnetime.Maintenance.Deadline,
    AshOnetime.Mix.Maintenance,
    AshOnetime.Maintenance.Report,
    AshOnetime.Maintenance.Status,
    AshOnetime.Oban,
    AshOnetime.Oban.MaintenanceWorker,
    AshOnetime.Plug,
    AshOnetime.Producer,
    AshOnetime.Recovery,
    AshOnetime.Recovery.Binding,
    AshOnetime.Recovery.Page,
    AshOnetime.Recovery.Pending,
    AshOnetime.Recovery.Result,
    AshOnetime.Recovery.Run,
    AshOnetime.RecoveryContext,
    AshOnetime.RecoveryInput,
    AshOnetime.ReplaySafety,
    AshOnetime.Resource,
    AshOnetime.Resource.Info,
    AshOnetime.Resource.ContextBoundary,
    AshOnetime.Resource.ContextBoundary.Options,
    AshOnetime.Resource.Onetime.Options,
    AshOnetime.Resource.Onetime.Protect,
    AshOnetime.Resource.Onetime.Protect.Options,
    AshOnetime.Resource.Onetime.Protect.Recovery,
    AshOnetime.Resource.Onetime.Protect.Recovery.Options,
    AshOnetime.Resource.Onetime.Protect.Response,
    AshOnetime.Resource.Onetime.Protect.Response.Options,
    AshOnetime.Resource.Protection,
    AshOnetime.Resource.Recovery,
    AshOnetime.Resource.Response,
    AshOnetime.Resource.Transformer,
    AshOnetime.Resource.Verifier,
    AshOnetime.Response,
    AshOnetime.Response.Contract,
    AshOnetime.ResponseClassifier,
    AshOnetime.Scope,
    AshOnetime.Signer,
    AshOnetime.Signer.Ed25519,
    AshOnetime.Signer.HMAC,
    AshOnetime.Store,
    AshOnetime.Store.Claim,
    AshOnetime.Store.Claim.Request,
    AshOnetime.Store.Postgres,
    AshOnetime.Store.Postgres.Target,
    AshOnetime.Store.Result,
    AshOnetime.Telemetry,
    AshOnetime.Test,
    AshOnetime.Token,
    AshOnetime.Transaction,
    AshOnetime.Transaction.Admission,
    AshOnetime.Verified,
    AshOnetime.Verifier,
    AshOnetime.Window,
    Inspect.AshOnetime.Delivery,
    Mix.Tasks.AshOnetime.Doctor,
    Mix.Tasks.AshOnetime.Gen.LogicalPartitions,
    Mix.Tasks.AshOnetime.Gen.Migrations,
    Mix.Tasks.AshOnetime.Install,
    Mix.Tasks.AshOnetime.Maintain
  ]

  @documented_modules [
    AshOnetime,
    AshOnetime.Cache,
    AshOnetime.Cache.Entry,
    AshOnetime.Cache.Ets,
    AshOnetime.Cache.None,
    AshOnetime.Boundary,
    AshOnetime.Boundary.Change,
    AshOnetime.Boundary.Query,
    AshOnetime.Canonical,
    AshOnetime.Changes.ReleaseHold,
    AshOnetime.Clock,
    AshOnetime.Codec,
    AshOnetime.Codec.ActionResult,
    AshOnetime.Codec.JSON,
    AshOnetime.Codec.Resource,
    AshOnetime.Delivery,
    AshOnetime.Error,
    AshOnetime.ExternalEffect,
    AshOnetime.Fingerprint,
    AshOnetime.Hold,
    AshOnetime.KeyCustody,
    AshOnetime.KeyCustody.Conformance,
    AshOnetime.KeyCustody.Local,
    AshOnetime.KeyCustody.Local.Material,
    AshOnetime.KeySource,
    AshOnetime.Install,
    AshOnetime.Maintenance,
    AshOnetime.Maintenance.Report,
    AshOnetime.Maintenance.Status,
    AshOnetime.Oban,
    AshOnetime.Oban.MaintenanceWorker,
    AshOnetime.Plug,
    AshOnetime.Producer,
    AshOnetime.Recovery,
    AshOnetime.Recovery.Page,
    AshOnetime.Recovery.Pending,
    AshOnetime.Recovery.Result,
    AshOnetime.Recovery.Run,
    AshOnetime.RecoveryContext,
    AshOnetime.RecoveryInput,
    AshOnetime.ReplaySafety,
    AshOnetime.Resource,
    AshOnetime.Resource.Info,
    AshOnetime.Resource.ContextBoundary,
    AshOnetime.Resource.Protection,
    AshOnetime.Resource.Recovery,
    AshOnetime.Resource.Response,
    AshOnetime.ResponseClassifier,
    AshOnetime.Scope,
    AshOnetime.Signer,
    AshOnetime.Signer.Ed25519,
    AshOnetime.Signer.HMAC,
    AshOnetime.Telemetry,
    AshOnetime.Test,
    AshOnetime.Token,
    AshOnetime.Transaction,
    AshOnetime.Verified,
    AshOnetime.Verifier,
    AshOnetime.Window,
    Mix.Tasks.AshOnetime.Doctor,
    Mix.Tasks.AshOnetime.Gen.LogicalPartitions,
    Mix.Tasks.AshOnetime.Gen.Migrations,
    Mix.Tasks.AshOnetime.Install,
    Mix.Tasks.AshOnetime.Maintain
  ]

  @exports %{
    AshOnetime => [
      deliver: 1,
      deliver: 2,
      recover_claim: 3,
      recover_claim: 4,
      replayed?: 1,
      reserved_verification_inputs: 0
    ],
    AshOnetime.Boundary => [
      append_if: 4,
      append_if: 5,
      read: 2,
      read: 3,
      sorted_lock_tags: 1
    ],
    AshOnetime.Changes.ReleaseHold => [
      atomic: 3,
      batch_change: 3,
      change: 3,
      init: 1,
      opt_schema: 0
    ],
    AshOnetime.Hold => [validate_reference: 1],
    AshOnetime.Boundary.Change => [atomic: 3, batch_change: 3, change: 3, init: 1, opt_schema: 0],
    AshOnetime.Boundary.Query => [predicate: 2, validate: 1],
    AshOnetime.Admission => [
      bounded_callback_context: 1,
      claim_recovery_state: 5,
      complete: 2,
      dispatch_reservation: 4,
      operation_hash: 1,
      prepare: 3,
      put_replay: 2,
      put_state: 2,
      put_test_state: 2,
      put_test_state: 3,
      put_test_store: 1,
      replay?: 1,
      reserve: 3,
      reserve_committed: 3,
      reset_test_store: 0,
      resolve: 5,
      sanitize_claim: 1,
      sanitize_request: 1,
      stamp_replay: 2,
      state: 1,
      trusted_context: 1,
      unavailable_error: 0
    ],
    AshOnetime.Cache => [authoritative_payload: 2, config: 1, key: 1, store: 3],
    AshOnetime.Cache.Entry => [],
    AshOnetime.Cache.Ets => [
      child_spec: 1,
      clear: 0,
      delete: 1,
      get: 1,
      handle_call: 3,
      handle_cast: 2,
      init: 1,
      max_entries: 0,
      put: 3,
      start_link: 0,
      start_link: 1,
      terminate: 2
    ],
    AshOnetime.Cache.None => [delete: 1, get: 1, put: 3],
    AshOnetime.Canonical => [bounds: 0, encode: 1, format: 0],
    AshOnetime.Clock => [now: 0],
    AshOnetime.Codec => [
      ash_resource?: 1,
      hard_limits: 0,
      max_bytes: 1,
      protect_only_ceilings: 0,
      structural_limits: 1,
      validate_tag: 1,
      validate_value: 2,
      validate_value: 3
    ],
    AshOnetime.Codec.ActionResult => [
      decode: 4,
      decode_envelope: 5,
      encode: 3,
      encode_envelope: 4,
      format_tag: 0
    ],
    AshOnetime.Codec.JSON => [
      decode: 4,
      encode: 3,
      format_tag: 0,
      pack: 4,
      unpack: 4,
      unpack_shape: 4
    ],
    AshOnetime.Codec.Resource => [
      decode: 4,
      decode_envelope: 5,
      encode: 3,
      encode_envelope: 4,
      format_tag: 0,
      normalize: 2,
      require_normalized: 2
    ],
    AshOnetime.Delivery => [
      claim: 3,
      complete: 2,
      complete_current: 2,
      deliver: 2,
      invalid: 0,
      key: 1,
      lost: 0,
      produce: 4,
      put_cell: 1,
      seal: 2
    ],
    AshOnetime.Error => [
      category: 1,
      code: 1,
      exception: 1,
      http_status: 1,
      message: 1,
      new: 2,
      new: 3
    ],
    AshOnetime.ExternalEffect => [operation_key: 1, put_result: 3, result: 1],
    AshOnetime.Fingerprint => [compute: 1, compute: 2],
    AshOnetime.KeyCustody => [],
    AshOnetime.KeyCustody.Conformance => [materials: 0, run: 2],
    AshOnetime.KeyCustody.Local => [algorithms: 0, sign: 4, verify: 5],
    AshOnetime.KeyCustody.Local.Material => [],
    AshOnetime.KeySource => [normalize: 1, references: 1],
    AshOnetime.Install => [
      declared?: 1,
      handle_before_compile: 1,
      identifier?: 1,
      prefixes: 1,
      refresh: 1,
      repo: 1,
      resolve: 1,
      roles: 1,
      settings: 1,
      start_link: 1,
      validate: 1
    ],
    AshOnetime.Maintenance => [
      read_status: 5,
      ready?: 1,
      ready?: 2,
      run: 1,
      run: 2,
      status: 1,
      status: 2
    ],
    AshOnetime.Maintenance.Report => [],
    AshOnetime.Maintenance.Status => [
      emit_retention: 2,
      emit_retention_unavailable: 2,
      invalid_schema: 5,
      invalid_schema: 6,
      refresh_interval: 1,
      schema: 4
    ],
    AshOnetime.Oban => [config: 2, cron: 1, verify: 2, verify_running: 2],
    AshOnetime.Oban.MaintenanceWorker => [perform: 1],
    AshOnetime.Plug => [call: 2, init: 1],
    AshOnetime.Producer => [],
    AshOnetime.Recovery => [
      guard_finalization: 2,
      pending: 2,
      pending: 3,
      recover_claim: 4,
      recovery_input: 5,
      run: 3,
      run_pending: 3,
      state: 3,
      state: 4
    ],
    AshOnetime.Recovery.Page => [],
    AshOnetime.Recovery.Pending => [run: 3],
    AshOnetime.Recovery.Result => [],
    AshOnetime.Recovery.Run => [run: 3],
    AshOnetime.RecoveryContext => [],
    AshOnetime.RecoveryInput => [],
    AshOnetime.ReplaySafety => [],
    AshOnetime.Resource => [],
    AshOnetime.Resource.Info => [
      context_boundary: 1,
      install: 1,
      protected?: 2,
      protection: 2,
      protections: 1,
      strategy: 2
    ],
    AshOnetime.Resource.ContextBoundary => [validate_fact_table: 1],
    AshOnetime.Resource.Protection => [],
    AshOnetime.Resource.Recovery => [],
    AshOnetime.Resource.Response => [],
    AshOnetime.ResponseClassifier => [classify: 3],
    AshOnetime.Scope => [normalize: 1, references: 1],
    AshOnetime.Signer => [],
    AshOnetime.Signer.Ed25519 => [algorithm: 0, sign: 2, verify: 3],
    AshOnetime.Signer.HMAC => [algorithm: 0, sign: 2, verify: 3],
    AshOnetime.Telemetry => [
      admission: 5,
      attach: 0,
      attach: 1,
      cache: 4,
      cleanup: 5,
      conflict: 4,
      detach: 0,
      detach: 1,
      encoding: 5,
      external_recovery: 5,
      fingerprint_mismatch: 3,
      handle_event: 4,
      handler_id: 0,
      handler_id: 1,
      reap: 5,
      replay: 5,
      store_uncertainty: 4,
      uncertain_exception: 2,
      untracked_execution: 3,
      verification: 5
    ],
    AshOnetime.Test => [assert_maintenance_configured: 2],
    AshOnetime.Token => [mint: 2, sign: 3, verify: 3],
    AshOnetime.Transaction => [
      claim_id: 1,
      complete: 2,
      complete: 3,
      idempotency: 2,
      nonce: 2,
      nonce_retention_deadline: 2,
      release: 2
    ],
    AshOnetime.Store => [
      claim: 2,
      claim_committed: 2,
      claim_committed: 3,
      cleanup: 2,
      cleanup: 3,
      committed_completion: 2,
      complete: 5,
      complete: 6,
      complete_external: 5,
      complete_external: 6,
      complete_external: 7,
      held_backlog: 1,
      held_backlog: 2,
      load: 3,
      lock_for_effect: 3,
      processing_backlog: 1,
      processing_backlog: 2,
      reap: 3,
      record_outcome_committed: 4,
      roll_partitions: 2
    ],
    AshOnetime.Store.Postgres => [
      claim: 2,
      claim_committed: 3,
      cleanup: 3,
      committed_completion: 2,
      complete: 5,
      complete: 6,
      complete_external: 5,
      complete_external: 6,
      complete_external: 7,
      for_repo: 1,
      for_repo: 2,
      for_repo: 3,
      grant_recovery: 3,
      held_backlog: 1,
      held_backlog: 2,
      held_backlog_query: 2,
      load: 3,
      lock_for_effect: 3,
      maintenance_parent_oid_cast: 0,
      maintenance_read: 3,
      maintenance_status: 4,
      maintenance_step: 4,
      nonce_retention_deadline: 4,
      pending_recovery: 5,
      processing_backlog: 1,
      processing_backlog: 2,
      reap: 3,
      record_outcome_committed: 4,
      recovery_claim: 4,
      release: 2,
      roll_partitions: 2,
      routine_schema: 1,
      target: 1,
      target: 2,
      with_dynamic_repo: 2
    ],
    AshOnetime.Verified => [new: 1],
    AshOnetime.Verifier => [],
    AshOnetime.Window => [
      cleanup_after: 3,
      cleanup_skew_margin_seconds: 0,
      valid_retention?: 3,
      validate: 5,
      validate_detailed: 5
    ],
    Mix.Tasks.AshOnetime.Gen.LogicalPartitions => [run: 1],
    Mix.Tasks.AshOnetime.Gen.Migrations => [
      configure_roles: 2,
      generate_logical_partitions: 1,
      render: 2,
      render_external_state_upgrade: 2,
      render_fact_tables: 2,
      render_logical_partition_upgrade: 2,
      render_maintenance_upgrade: 2,
      render_operation_hold_upgrade: 2,
      run: 1,
      timestamp: 0
    ],
    Mix.Tasks.AshOnetime.Install => [
      igniter: 1,
      info: 2,
      run: 1
    ],
    Mix.Tasks.AshOnetime.Doctor => [
      floor_status: 1,
      run: 1,
      schema_status: 1
    ],
    Mix.Tasks.AshOnetime.Maintain => [run: 1]
  }

  # Pin every project-authored public export, including internal contract seams.
  @pinned_internal_modules [
    AshOnetime.Admission,
    AshOnetime.Store,
    AshOnetime.Store.Postgres
  ]

  # Compare exports authored in each module's source AST.
  # Framework-injected exports are outside this package's API census.

  test "the production module and public documentation censuses are exact" do
    {:ok, application_modules} = :application.get_key(:ash_onetime, :modules)

    actual =
      Enum.reject(application_modules, fn module ->
        name = Atom.to_string(module)

        String.starts_with?(name, "Elixir.AshOnetime.Test.") or
          String.starts_with?(name, "Elixir.Inspect.AshOnetime.Test")
      end)

    assert Enum.sort(actual) == Enum.sort(@production_modules)

    documented =
      Enum.filter(actual, fn module ->
        match?({:docs_v1, _, _, _, %{}, _, _}, Code.fetch_docs(module))
      end)

    assert Enum.sort(documented) == Enum.sort(@documented_modules)
  end

  test "dependency, package, and application boundaries are exact" do
    dependency_names = Mix.Project.config()[:deps] |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    assert dependency_names ==
             Enum.sort([
               :ash,
               :ash_postgres,
               :ash_sql,
               :credo,
               :db_connection,
               :dialyxir,
               :ecto_sql,
               :ex_check,
               :ex_doc,
               :igniter,
               :jason,
               :mint,
               :mix_audit,
               :oban,
               :plug,
               :postgrex,
               :sobelow,
               :spark,
               :simple_sat,
               :stream_data,
               :telemetry
             ])

    assert Mix.Project.config()[:package][:files] == [
             "lib",
             "priv/templates",
             "priv/vectors",
             "documentation",
             "mix.exs",
             "README.md",
             "CHANGELOG.md",
             "CONTRIBUTING.md",
             "SECURITY.md",
             "LICENSE",
             "usage-rules.md"
           ]

    assert AshOnetime.MixProject.application() == [
             mod: {AshOnetime.Application, []},
             extra_applications: [:crypto, :logger]
           ]

    assert Application.spec(:ash_onetime, :mod) == {AshOnetime.Application, []}
  end

  test "documented public exports are exact" do
    # Compare the snapshot with project-authored exports, excluding framework injections.
    actual =
      Map.new(@documented_modules ++ @pinned_internal_modules, fn module ->
        {module, project_owned_arity_set(module)}
      end)

    assert actual == @exports
  end

  test "AshOnetime.Error is a Splode error so its typed code survives the Ash pipeline" do
    # AshOnetime.Error must be a Splode leaf.
    # Ash must preserve its typed code through the error pipeline.
    # Load the module before checking exported functions.
    # An unloaded module otherwise appears to export nothing.
    Code.ensure_compiled(AshOnetime.Error)

    assert function_exported?(AshOnetime.Error, :splode_error?, 0)
    assert AshOnetime.Error.splode_error?() == true
    assert AshOnetime.Error.error_class?() == false

    error = AshOnetime.Error.new(:nonce_already_used, "nonce was already used")
    assert Ash.Error.ash_error?(error) == true
    assert error.class == :invalid
  end

  test "provider-crypto dependencies stay absent" do
    source = Path.wildcard("lib/**/*.ex") |> Enum.map_join("\n", &File.read!/1)

    for forbidden <- [
          "Aws.KMS",
          "GoogleApi.CloudKMS",
          "ExAws"
        ] do
      refute String.contains?(String.downcase(source), String.downcase(forbidden))
    end
  end

  # The set of `{name, arity}` the module AUTHORS in its own source, parsed from the
  # beam's recorded source path. Guards and default args (`\\`) are unwrapped so a
  # multi-arity clause yields every effective arity. Used to separate project-owned
  # exports from framework-injected ones without a hand-maintained allowlist.
  defp project_defined_arity_set(module) do
    source_path = List.to_string(module.__info__(:compile)[:source])
    {:ok, source} = File.read(source_path)
    {:ok, ast} = Code.string_to_quoted(source, columns: true)

    {_, defined} =
      Macro.prewalk(ast, [], fn
        {:def, _, [head | _rest]} = node, acc ->
          {node, arity_pairs(head) ++ acc}

        node, acc ->
          {node, acc}
      end)

    MapSet.new(defined)
  end

  # Unwraps a `def` head (which may be guarded by `when`) into its `{name, arity}`
  # pairs, expanding default args: `def f(a, b \\ nil)` yields `{f, 2}` and `{f, 1}`.
  defp arity_pairs({:when, _, [head | _guards]}), do: arity_pairs(head)

  defp arity_pairs({name, _meta, args}) when is_atom(name) and is_list(args) do
    base = length(args)
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    Enum.map(0..defaults, fn delta -> {name, base - delta} end)
  end

  defp arity_pairs({name, _meta, nil}) when is_atom(name), do: [{name, 0}]
  defp arity_pairs(_), do: []

  defp project_owned_arity_set(module) do
    module.__info__(:functions)
    |> MapSet.new()
    |> MapSet.intersection(project_defined_arity_set(module))
    |> MapSet.to_list()
    |> Enum.sort()
  end
end
