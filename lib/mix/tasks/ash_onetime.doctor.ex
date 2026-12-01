# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Doctor do
  @moduledoc """
  Checks the install health of `ash_onetime`: the Ash security floor, Oban queue configuration,
  and prefix validity. Run after install and after each upgrade to catch the silent-failure modes
  that have no runtime signal.

      mix ash_onetime.doctor --repo MyApp.Repo
      mix ash_onetime.doctor --repo MyApp.Repo --prefix tenant_1

  **Checks:**

  - **Ash floor** (fatal) requires Ash 3.38.1 or later, the security floor in
    `mix.exs` `ash_requirement/0`.
  - **Oban queues** (advisory when Oban loaded): the three maintenance workers require
    `:ash_onetime_cleanup`, `:ash_onetime_reap`, and `:ash_onetime_partitions`. A missing
    `:ash_onetime_partitions` queue silently stops forward partition creation, so new payloads
    route to `_default`, which is never reclaimed as a table. The doctor scans the consumer's Oban config for the three queues and
    warns on any missing. This is advisory — a consumer may configure Oban dynamically at runtime.
  - **Prefix validity** (when `--prefix` given): the prefix must be 1..63 bytes (PostgreSQL's
    NAMEDATALEN bound).
  - **Schema currency** (fatal, only with `--live`): queries the database (read-only, catalog
    tables) and fails when the installed schema is not current for this package version — the
    failure mode of upgrading the package without running its migrations. Checks: the
    `logical_partition` column on both claim tables (the 1.1 logical-partition upgrade), the
    `ash_onetime_response_payloads` partitioned table and its `_default` partition, the cleanup, reap and response-expiry functions (by name and arity), the claim and
    outcome guards, durable external state, and the
    operation-hold column, validated CHECK, partial indexes, and function definitions.
    Also checks ALWAYS firing on package triggers, including fact tables and partitions,
    event-trigger function ownership and holders, and refuses owner-equivalent runtime
    roles. Run the live doctor once for each runtime role using its own connection.
    Prints held and unresolved external backlogs and oldest admission ages; when row security applies to this
    role, labels the figures as visible rows rather than an installation total.

      mix ash_onetime.doctor --repo MyApp.Repo --live
      mix ash_onetime.doctor --repo MyApp.Repo --live --prefix tenant_1

    Without `--live` the doctor stays offline (compile-env checks only). The schema checked is
    `--prefix` when given, else `public`.

  Exits non-zero only on a FAIL (Ash below floor, missing `--repo`, invalid `--prefix`, or — with
  `--live` — a missing/stale schema). Advisory warnings return `:ok`.
  """

  use Mix.Task

  alias AshOnetime.Store
  alias AshOnetime.Store.Postgres
  alias Ecto.Adapters.SQL

  @shortdoc "Checks ash_onetime install health (Ash floor, Oban queues, prefix validity)"

  @switches [repo: :string, prefix: :string, live: :boolean]

  # Matches mix.exs ash_requirement/0 (ADR 0004); change both together.
  # rule:doctor-ash-floor
  @ash_floor Version.parse!("3.38.1")

  # The three required Oban queues (authoritative source: the three `use Oban.Worker, queue:`
  # declarations in lib/ash_onetime/oban/{cleanup,reap,partition}_worker.ex).
  @required_oban_queues [:ash_onetime_cleanup, :ash_onetime_reap, :ash_onetime_partitions]

  @impl Mix.Task
  def run(arguments) do
    Mix.Task.run("compile")
    {options, positional, invalid} = OptionParser.parse(arguments, strict: @switches)

    if positional != [] or invalid != [],
      do: Mix.raise("invalid ash_onetime doctor arguments")

    repo = parse_repo!(options[:repo])
    prefix = parse_prefix!(options[:prefix])

    failures =
      [
        &check_ash_floor/0,
        &check_oban_queues/0,
        fn -> check_prefix(prefix) end,
        fn -> if options[:live], do: check_schema(repo, prefix), else: :ok end
      ]
      |> Enum.map(& &1.())
      |> Enum.filter(&(&1 == :fail))

    if failures == [] do
      Mix.shell().info("\nash_onetime doctor: all checks passed.")
      :ok
    else
      Mix.raise("ash_onetime doctor: #{length(failures)} check(s) failed")
    end
  end

  # Pure verdicts for the Ash floor and the Oban queue advisory, extracted so the reject
  # path and the not-loaded arm are directly testable — the running application's Ash
  # version and Oban load state cannot be varied inside the test environment. The
  # private check functions below only render these results.
  @doc false
  def floor_status(nil),
    do: {:fail, "Ash is not loaded — ash_onetime requires Ash >= #{@ash_floor}."}

  @doc false
  def floor_status(version) do
    if Version.compare(version, @ash_floor) == :lt do
      {:fail,
       "Ash #{version} is below the security floor #{@ash_floor}. " <>
         "Upgrade Ash to >= #{@ash_floor} (CVE-justified, see mix.exs ash_requirement/0)."}
    else
      :ok
    end
  end

  @doc false
  def oban_queue_status(false, _configured_queues), do: {:ok, :oban_not_loaded}

  @doc false
  def oban_queue_status(true, configured_queues) do
    missing = Enum.reject(@required_oban_queues, &MapSet.member?(configured_queues, &1))

    cond do
      Enum.empty?(configured_queues) -> {:ok, :no_queue_config}
      missing == [] -> {:ok, :all_configured}
      true -> {:warn, {:missing, missing}}
    end
  end

  defp check_ash_floor do
    version = running_ash_version()

    case floor_status(version) do
      :ok ->
        Mix.shell().info("[OK]  Ash #{version} >= floor #{@ash_floor}.")
        :ok

      {:fail, message} ->
        Mix.shell().error("[FAIL] #{message}")
        :fail
    end
  end

  defp running_ash_version do
    case Application.spec(:ash, :vsn) do
      nil -> nil
      vsn -> Version.parse!(to_string(vsn))
    end
  end

  defp check_oban_queues do
    # Short-circuit the queue scan when Oban is absent — collect_oban_queues/0 is wasted
    # work without an Oban config to find.
    status =
      if Code.ensure_loaded?(Oban),
        do: oban_queue_status(true, collect_oban_queues()),
        else: oban_queue_status(false, MapSet.new())

    render_oban_status(status)
  end

  defp render_oban_status({:ok, :oban_not_loaded}) do
    Mix.shell().info(
      "[OK]  Oban not loaded — optional workers compile out; no queue check needed."
    )

    :ok
  end

  defp render_oban_status({:ok, :no_queue_config}) do
    Mix.shell().info(
      "[WARN] Oban is loaded but no queues found in Application config. " <>
        "If you configure Oban programmatically, verify these three queues exist: " <>
        "#{inspect(@required_oban_queues)}. " <>
        "See documentation/topics/operations/operations.md#upgrade-check for the stuck-available SQL."
    )

    :ok
  end

  defp render_oban_status({:ok, :all_configured}) do
    Mix.shell().info(
      "[OK]  All three required Oban queues configured: #{inspect(@required_oban_queues)}."
    )

    :ok
  end

  defp render_oban_status({:warn, {:missing, missing}}) do
    for queue <- missing do
      Mix.shell().info(
        "[WARN] Oban queue #{inspect(queue)} is not in the Application config. " <>
          "Add it to your Oban `queues:` config or the corresponding worker's jobs will sit unscheduled."
      )
    end

    Mix.shell().info(
      "      See documentation/topics/operations/operations.md#upgrade-check for the stuck-available SQL " <>
        "to detect an unconfigured queue."
    )

    :ok
  end

  defp collect_oban_queues do
    # Best-effort scan of Application env for Oban config with a `queues:` keyword. Oban config
    # is typically `config :my_app, Oban, queues: [...]` or `config :oban, Oban, queues: [...]`.
    # A consumer may configure dynamically (Programmatic config), in which case this scan finds
    # nothing and the advisory covers that case.
    for app <- [:oban | Enum.map(Application.loaded_applications(), &elem(&1, 0))],
        reduce: MapSet.new() do
      acc ->
        MapSet.union(acc, configured_queue_keys(Application.get_env(app, Oban)))
    end
  end

  defp configured_queue_keys(opts) when is_list(opts) do
    case Keyword.get(opts, :queues) do
      queues when is_list(queues) -> MapSet.new(Keyword.keys(queues))
      _other -> MapSet.new()
    end
  end

  defp configured_queue_keys(_other), do: MapSet.new()

  defp check_prefix(nil), do: :ok

  defp check_prefix(prefix) when is_binary(prefix) do
    if byte_size(prefix) in 1..63 do
      Mix.shell().info("[OK]  Prefix #{inspect(prefix)} is 1..63 bytes (NAMEDATALEN bound).")
      :ok
    else
      Mix.shell().error(
        "[FAIL] Prefix #{inspect(prefix)} is #{byte_size(prefix)} bytes; must be 1..63."
      )

      :fail
    end
  end

  # -- helpers mirrored from the runtime task family (reap.ex:59-78) --

  # -- live schema-currency check (--live) --
  #
  # All catalog reads target pg_catalog (pg_class/pg_attribute/pg_trigger/pg_proc), never
  # information_schema: system catalogs are not privilege-filtered, so a least-privilege
  # SELECT-only connection role still gets true verdicts instead of empty result sets.

  # Every table carrying the logical-partition authority component: both claim tables AND
  # the response-payloads table (the 1.1 upgrade adds the column to all three — checking
  # only the claim tables would pass a schema whose payload writes then fail).
  @authority_tables [
    "ash_onetime_idempotency_claims",
    "ash_onetime_nonce_claims",
    "ash_onetime_response_payloads"
  ]
  @expected_functions [
    {"ash_onetime_cleanup_idempotency", 1},
    {"ash_onetime_cleanup_nonce", 1},
    {"ash_onetime_reap_idempotency", 2},
    {"ash_onetime_expire_responses", 1}
  ]
  @expected_triggers ~w(ash_onetime_idempotency_delete_guard ash_onetime_nonce_delete_guard ash_onetime_idempotency_update_guard ash_onetime_effect_outcome_guard ash_onetime_effect_outcome_bound)

  @claim_tables ~w(ash_onetime_idempotency_claims ash_onetime_nonce_claims ash_onetime_effect_outcomes)

  @external_state_sql """
  SELECT (SELECT count(*)=5 FROM pg_attribute a
    WHERE a.attrelid=to_regclass(format('%I.ash_onetime_idempotency_claims',$1::text))
      AND NOT a.attisdropped AND (a.attname,a.atttypid) IN (
        ('effect_local','boolean'::regtype),('effect_attempt','bigint'::regtype),
        ('response_retain_until','timestamptz'::regtype),('response_expired_at','timestamptz'::regtype),
        ('hold_reference','text'::regtype)))
    AND to_regclass(format('%I.ash_onetime_effect_outcomes',$1::text)) IS NOT NULL
    -- rule:doctor-rollback-journal
    AND to_regclass(format('%I.ash_onetime_external_state_restore',$1::text)) IS NOT NULL
    AND (SELECT count(*)=4 FROM pg_constraint k
      WHERE k.conrelid=to_regclass(format('%I.ash_onetime_idempotency_claims',$1::text))
        AND k.convalidated AND k.conname IN ('ash_onetime_idempotency_claims_effect_check',
          'ash_onetime_idempotency_claims_processing_check',
          'ash_onetime_idempotency_claims_deadline_order_check',
          'ash_onetime_idempotency_claims_complete_check'))
  """

  @logical_partition_sql """
  SELECT c.relname
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'logical_partition'
  WHERE n.nspname = $1 AND c.relname = ANY($2)
  """
  @payload_table_sql """
  SELECT 1
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1 AND c.relname = 'ash_onetime_response_payloads'
    AND c.relkind = 'p'
  """
  # The relpartbound = 'DEFAULT' predicate is load-bearing: a RANGE partition coincidentally
  # named ..._default must not satisfy the default-partition verdict.
  @default_partition_sql """
  SELECT 1
  FROM pg_inherits inheritance
  JOIN pg_class parent ON parent.oid = inheritance.inhparent
  JOIN pg_namespace parent_namespace ON parent_namespace.oid = parent.relnamespace
  JOIN pg_class child ON child.oid = inheritance.inhrelid
  WHERE parent_namespace.nspname = $1
    AND parent.relname = 'ash_onetime_response_payloads'
    AND child.relname = 'ash_onetime_response_payloads_default'
    AND pg_get_expr(child.relpartbound, child.oid) = 'DEFAULT'
  """
  @function_sql """
  SELECT p.proname, p.pronargs
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname::text = ANY($1::text[]) AND p.proname = ANY($2)
  """
  # Constrained to the claim tables by tgrelid — an identically named trigger on an
  # unrelated table must not satisfy the verdict — and DISTINCT because PostgreSQL clones
  # parent triggers onto every hash/range partition under the same name (a hash-partitioned
  # install reports the parent trigger plus one row per clone).
  @trigger_sql """
  SELECT DISTINCT t.tgname
  FROM pg_trigger t
  JOIN pg_class c ON c.oid = t.tgrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = $1 AND NOT t.tgisinternal
    AND c.relname = ANY($2)
  """

  @trigger_modes_sql """
  WITH RECURSIVE relations(oid) AS (
    SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
    -- rule:M-doctor-fact-schema
    WHERE (n.nspname=$1 AND c.relname=ANY($2)) OR EXISTS (
      SELECT 1 FROM pg_catalog.pg_trigger t
      WHERE t.tgrelid=c.oid AND t.tgfoid=pg_catalog.to_regprocedure(pg_catalog.format('%I.ash_onetime_fact_append_only()',$1)))
    UNION SELECT i.inhrelid FROM pg_catalog.pg_inherits i JOIN relations r ON r.oid=i.inhparent
  ) SELECT n.nspname,c.relname,t.tgname,t.tgenabled::text
  FROM relations r JOIN pg_catalog.pg_trigger t ON t.tgrelid=r.oid
  JOIN pg_catalog.pg_class c ON c.oid=r.oid JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  JOIN pg_catalog.pg_proc p ON p.oid=t.tgfoid
  WHERE p.proname=ANY($3) AND p.pronamespace IN (pg_catalog.to_regnamespace($1),pg_catalog.to_regnamespace($4))
    AND t.tgenabled<>'A' ORDER BY n.nspname,c.relname,t.tgname
  """

  @runtime_owner_sql """
  SELECT current_user,pg_catalog.pg_has_role(current_user,c.relowner,'MEMBER')
    OR pg_catalog.pg_has_role(current_user,c.relowner,'MEMBER WITH ADMIN OPTION')
  FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname=$1 AND c.relname='ash_onetime_response_payloads'
  """

  @event_owner_sql """
  SELECT e.evtname,p.oid::regprocedure::text,r.rolname,holder.rolname
  FROM pg_catalog.pg_event_trigger e JOIN pg_catalog.pg_proc p ON p.oid=e.evtfoid
  JOIN pg_catalog.pg_roles r ON r.oid=p.proowner
  CROSS JOIN pg_catalog.pg_database db JOIN pg_catalog.pg_roles dbowner ON dbowner.oid=db.datdba
  CROSS JOIN pg_catalog.pg_class package JOIN pg_catalog.pg_namespace n ON n.oid=package.relnamespace
  LEFT JOIN LATERAL (
    SELECT h.rolname FROM pg_catalog.pg_roles h
    WHERE pg_catalog.pg_has_role(h.oid,CASE WHEN r.rolname='pg_database_owner' THEN db.datdba ELSE r.oid END,'MEMBER')
      AND NOT h.rolsuper AND NOT pg_catalog.pg_has_role(h.oid,package.relowner,'MEMBER')
    ORDER BY h.rolname LIMIT 1
  ) holder ON r.oid<>package.relowner
  WHERE db.datname=current_database() AND n.nspname=$1 AND package.relname='ash_onetime_response_payloads'
    AND (NOT (r.oid=package.relowner OR r.rolsuper OR
      (r.rolname='pg_database_owner' AND (db.datdba=package.relowner OR dbowner.rolsuper)))
      OR holder.rolname IS NOT NULL) ORDER BY e.evtname
  """

  @operation_hold_sql """
  SELECT EXISTS (
    SELECT 1 FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = $1 AND c.relname = 'ash_onetime_idempotency_claims'
      AND EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid = c.oid
        AND a.attname = 'hold_reference' AND NOT a.attisdropped AND a.atttypid = 'text'::regtype AND NOT a.attnotnull)
      AND EXISTS (SELECT 1 FROM pg_catalog.pg_constraint k WHERE k.conrelid = c.oid
        AND k.conname = 'ash_onetime_idempotency_claims_hold_check' AND k.convalidated
        AND pg_catalog.pg_get_constraintdef(k.oid) LIKE '%hold_reference IS NULL%octet_length(hold_reference)%1%255%state%complete%')
      AND (SELECT count(*) FROM pg_catalog.pg_index i
        JOIN pg_catalog.pg_class idx ON idx.oid = i.indexrelid
        WHERE i.indrelid = c.oid AND i.indisvalid AND (
          (idx.relname = 'ash_onetime_idempotency_claims_cleanup_index'
           AND pg_catalog.pg_get_indexdef(i.indexrelid) LIKE '%(retain_until) WHERE%state%complete%hold_reference IS NULL%') OR
          (idx.relname = 'ash_onetime_idempotency_claims_hold_index'
           AND pg_catalog.pg_get_indexdef(i.indexrelid) LIKE '%(logical_partition, hold_reference) WHERE%hold_reference IS NOT NULL%')
        )) = 2
      AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class old_index
        WHERE old_index.relnamespace = n.oid AND old_index.relname = 'ash_onetime_idempotency_claims_retain_until_index')
      AND EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.pronamespace IN (n.oid,to_regnamespace($2))
        AND p.proname = 'ash_onetime_guard_idempotency_delete' AND p.pronargs = 0
        AND p.prosrc LIKE '%IF OLD.hold_reference IS NOT NULL THEN%')
      AND EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.pronamespace IN (n.oid,to_regnamespace($2))
        AND p.proname = 'ash_onetime_cleanup_idempotency' AND p.pronargs = 1
        AND p.prosrc LIKE '%AND hold_reference IS NULL%')
  )
  """

  @row_security_sql """
  SELECT c.relrowsecurity AND (c.relforcerowsecurity OR c.relowner <> r.oid)
         AND NOT r.rolsuper AND NOT r.rolbypassrls
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN pg_catalog.pg_roles r
  WHERE n.nspname = $1 AND c.relname = 'ash_onetime_idempotency_claims'
    AND r.rolname = current_user
  """

  defp check_held_backlog(repo, schema) do
    target = Postgres.for_repo(repo, schema)

    with {:ok, security} <- query(repo, @row_security_sql, [schema]),
         {:ok, backlog} <- Store.held_backlog(target) do
      scope =
        if security.rows == [[true]],
          do: "rows visible to this role, not an installation total",
          else: "installation total"

      age =
        if is_nil(backlog.oldest_age_seconds), do: "none", else: "#{backlog.oldest_age_seconds}s"

      Mix.shell().info(
        "Held idempotency claims: #{backlog.held_count}; oldest age: #{age} (#{scope})."
      )

      check_external_backlog(repo, schema, scope)
    else
      _failure -> live_query_failure(repo, "held backlog could not be read")
    end
  end

  defp check_external_backlog(repo, schema, scope) do
    quoted = ~s("#{String.replace(schema, "\"", "\"\"")}")

    sql = """
    SELECT state,count(*),extract(epoch FROM (statement_timestamp()-min(admitted_at)))::bigint
    FROM (
      SELECT c.admitted_at,CASE WHEN c.effect_attempt=0 THEN 'unknown'
        ELSE coalesce(o.outcome,'unresolved') END AS state
      FROM #{quoted}.ash_onetime_idempotency_claims c
      LEFT JOIN #{quoted}.ash_onetime_effect_outcomes o ON o.claim_id=c.id AND o.attempt=c.effect_attempt
        AND (to_jsonb(o)->>'operation_hash' IS NULL OR (to_jsonb(o)->>'operation_hash')::bytea=c.operation_hash)
        AND (to_jsonb(o)->>'logical_partition' IS NULL OR to_jsonb(o)->>'logical_partition'=c.logical_partition)
      WHERE c.state='processing' AND NOT c.effect_local
    ) external GROUP BY state
    """

    case query(repo, sql, []) do
      {:ok, result} ->
        rows = Map.new(result.rows, fn [state, count, age] -> {state, {count, age}} end)

        for state <- ~w(unresolved held absent_proven unknown) do
          {count, age} = Map.get(rows, state, {0, nil})

          render_external_backlog(state, count, age, scope)
        end

        :ok

      {:error, reason} ->
        live_query_failure(repo, reason)
    end
  end

  defp render_external_backlog(state, count, age, scope) do
    age = if age, do: "#{age}s", else: "none"
    Mix.shell().info("External #{state}: #{count}; oldest age: #{age} (#{scope}).")
  end

  defp check_schema(repo, prefix) do
    schema = prefix || "public"

    with :ok <- ensure_repo_started(repo),
         {:ok, facts} <- live_schema_facts(repo, schema) do
      status = render_schema_verdicts(schema_status(facts) ++ authority_status(facts), schema)
      if status == :ok, do: check_held_backlog(repo, schema), else: status
    else
      {:error, reason} -> live_query_failure(repo, reason)
    end
  end

  # Evaluate catalog facts gathered by live_schema_facts/2.
  # A missing schema item is FAIL, never WARN.
  # The installed schema must match the running package
  # before admission can rely on its database invariants.
  @doc false
  @spec schema_status(map()) :: [{:ok | :fail, String.t()}]
  def schema_status(facts) do
    [
      {length(facts.logical_partition_tables) == length(@authority_tables),
       "logical_partition column present on all three authority tables " <>
         "(found on: #{inspect(Enum.sort(facts.logical_partition_tables))})"},
      {Map.get(facts, :operation_hold, false),
       "operation-hold column, validated check, indexes, and functions current"},
      {Map.get(facts, :external_state, false),
       "external-state columns, checks, outcome relation and rollback journal current"},
      {facts.payload_table, "ash_onetime_response_payloads table present"},
      {facts.default_partition, "ash_onetime_response_payloads_default partition present"},
      {MapSet.new(facts.functions) == MapSet.new(@expected_functions),
       "cleanup/reap/expiry functions present with exact arities"},
      {Enum.sort(Enum.uniq(facts.triggers)) == Enum.sort(@expected_triggers),
       "claim and outcome guard triggers present (found: #{inspect(Enum.sort(Enum.uniq(facts.triggers)))})"}
    ]
    |> Enum.map(fn {passed?, message} ->
      if passed?, do: {:ok, message}, else: {:fail, message}
    end)
  end

  defp authority_status(facts) do
    firing =
      Enum.map(facts.trigger_modes, fn [schema, table, trigger, mode] ->
        {:fail,
         "package trigger #{schema}.#{table}.#{trigger} has firing mode #{mode}; use ALTER TABLE ... ENABLE ALWAYS TRIGGER #{trigger}"}
      end)

    # rule:M-evt-doctor
    events =
      Enum.map(facts.event_owners, fn [trigger, function, owner, holder] ->
        {:fail,
         "event trigger #{trigger}, function #{function}, owner #{owner}, holder #{holder || "none"} is untrusted"}
      end)

    # rule:M-doctor-runtime
    runtime =
      Enum.flat_map(facts.runtime_owner, fn
        [role, true] -> [{:fail, "runtime role #{role} is owner-equivalent to the package owner"}]
        [_role, false] -> []
      end)

    firing ++ events ++ runtime
  end

  defp live_schema_facts(repo, schema) do
    with {:ok, columns} <- query(repo, @logical_partition_sql, [schema, @authority_tables]),
         {:ok, payload} <- query(repo, @payload_table_sql, [schema]),
         {:ok, default} <- query(repo, @default_partition_sql, [schema]),
         {:ok, functions} <-
           query(repo, @function_sql, [
             [schema, Postgres.routine_schema(schema)],
             Enum.map(@expected_functions, &elem(&1, 0))
           ]),
         {:ok, triggers} <- query(repo, @trigger_sql, [schema, @claim_tables]),
         {:ok, trigger_modes} <-
           query(repo, @trigger_modes_sql, [
             schema,
             @claim_tables,
             [
               "ash_onetime_guard_idempotency_delete",
               "ash_onetime_guard_nonce_delete",
               "ash_onetime_guard_idempotency_update",
               "ash_onetime_guard_effect_outcome",
               "ash_onetime_bound_effect_outcome",
               "ash_onetime_fact_append_only"
             ],
             Postgres.routine_schema(schema)
           ]),
         {:ok, external_state} <- query(repo, @external_state_sql, [schema]),
         {:ok, runtime_owner} <- query(repo, @runtime_owner_sql, [schema]),
         {:ok, event_owners} <- query(repo, @event_owner_sql, [schema]),
         {:ok, hold} <-
           query(repo, @operation_hold_sql, [
             schema,
             Postgres.routine_schema(schema)
           ]) do
      {:ok,
       %{
         logical_partition_tables: Enum.map(columns.rows, &hd/1),
         payload_table: payload.num_rows == 1,
         default_partition: default.num_rows == 1,
         functions: Enum.map(functions.rows, &List.to_tuple/1),
         triggers: Enum.map(triggers.rows, &hd/1),
         operation_hold: hold.rows == [[true]],
         external_state: external_state.rows == [[true]],
         trigger_modes: trigger_modes.rows,
         runtime_owner: runtime_owner.rows,
         event_owners: event_owners.rows
       }}
    end
  end

  # The live doctor supplies SQL module constants and binds every input as a parameter.
  # sobelow_skip ["SQL.Query"]
  defp query(repo, sql, params) do
    case SQL.query(repo.get_dynamic_repo(), sql, params) do
      {:ok, result} -> {:ok, result}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  defp ensure_repo_started(repo) do
    # A cold `mix ash_onetime.doctor --live` VM has no applications started: a bare
    # repo.start_link/1 then dies through its linked DBConnection processes with an EXIT
    # that reaches the task (crash, not verdict). Load the app config, ensure the DB stack,
    # and catch exits so every failure becomes a verdict line instead of a crash.
    Mix.Task.run("app.config")

    _ = Enum.map([:db_connection, :postgrex, :ecto_sql], &Application.ensure_all_started/1)

    try do
      case repo.start_link() do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, _reason} -> {:error, "repo failed to start (see application logs)"}
      end
    catch
      :exit, _reason -> {:error, "repo failed to start (see application logs)"}
    end
  end

  defp render_schema_verdicts(verdicts, schema) do
    Mix.shell().info("\nSchema currency (schema #{inspect(schema)}):")

    Enum.each(verdicts, fn
      {:ok, message} -> Mix.shell().info("[OK]  #{message}")
      {:fail, message} -> Mix.shell().error("[FAIL] #{message}")
    end)

    if Enum.any?(verdicts, &match?({:fail, _}, &1)) do
      Mix.shell().error(
        "      The schema is not current for this package version — run the outstanding " <>
          "ash_onetime migrations (see documentation/topics/operations/upgrading.md)."
      )

      :fail
    else
      :ok
    end
  end

  defp live_query_failure(repo, reason) do
    Mix.shell().error("[FAIL] live schema check could not query #{inspect(repo)}: #{reason}")

    :fail
  end

  defp parse_repo!(nil), do: Mix.raise("--repo is required")

  defp parse_repo!(name) when is_binary(name) do
    repo = Module.safe_concat(String.split(name, ".", trim: true))

    if Code.ensure_loaded?(repo) and function_exported?(repo, :config, 0) do
      repo
    else
      Mix.raise("repo is not available")
    end
  rescue
    ArgumentError -> Mix.raise("repo is not available")
  end

  defp parse_prefix!(nil), do: nil

  defp parse_prefix!(prefix) when is_binary(prefix) and byte_size(prefix) in 1..63,
    do: prefix

  defp parse_prefix!(_prefix), do: Mix.raise("invalid --prefix")
end
