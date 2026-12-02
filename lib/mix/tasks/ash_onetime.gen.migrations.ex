# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Gen.Migrations do
  @moduledoc """
  Generates installation and upgrade migrations for the PostgreSQL claim store.

  See [Operations](../../../documentation/topics/operations/operations.md) and
  [Upgrades](../../../documentation/topics/operations/upgrading.md).

      mix ash_onetime.gen.migrations --repo MyApp.Repo --role-config my_app:maintenance_role --status-role-config my_app:status_roles
      mix ash_onetime.gen.migrations --repo MyApp.Repo --operation-hold
      mix ash_onetime.gen.migrations --repo MyApp.Repo --prefix store --maintenance --role-config my_app:maintenance_role
      mix ash_onetime.gen.migrations --repo MyApp.Repo --claims hash --claim-partitions 8
      mix ash_onetime.gen.migrations --repo MyApp.Repo --fact-tables ledger_facts,payment_facts

  `--operation-hold` generates the reversible upgrade for an existing installation,
  detecting plain or hash-partitioned claims and building indexes concurrently. It cannot
  be combined with install-only options. Apply it before running hold-aware callers.

  `--fact-tables` additionally generates the append-only fact tables backing
  `context_boundary` declarations (one migration creating every named table).
  Use `--tenants` to write to the repo tenant migration directory.
  Pass `--role-config OTP_APP:KEY` and `--status-role-config OTP_APP:KEY` to resolve
  roles from application configuration supplied by the deployment at migration time.
  With Igniter available, the repeatable `--status-role` flag writes the current
  application's `:status_roles` setting and generates a reference to it.
  """

  use Mix.Task

  import Mix.Generator, only: [create_directory: 1, create_file: 2]

  alias AshOnetime.Resource.ContextBoundary

  @shortdoc "Generates ash_onetime PostgreSQL migrations"
  # rule:unique-constraint
  @collision_constraint "UNIQUE (logical_partition, operation_hash, scope_hash, key_hash)"
  @switches [
    repo: :string,
    operation_hold: :boolean,
    maintenance: :boolean,
    role_config: :string,
    status_role: :keep,
    status_role_config: :string,
    prefix: :string,
    claims: :string,
    claim_partitions: :integer,
    fact_tables: :string,
    tenants: :boolean,
    migrations_path: :string,
    partition_start: :string,
    timestamp: :string
  ]

  @impl Mix.Task
  def run(arguments) do
    Mix.Task.run("compile")
    {options, positional, invalid} = OptionParser.parse(arguments, strict: @switches)

    if positional != [] or invalid != [] do
      Mix.raise("invalid ash_onetime migration generator arguments")
    end

    repo = parse_repo!(options[:repo])

    if Keyword.has_key?(options, :status_role) do
      generate_with_status_roles(repo, options)
    else
      {result, files} = migration_files(repo, options, role_options(options))

      for {file, source} <- files do
        create_directory(Path.dirname(file))
        create_file(file, source)
      end

      result
    end
  end

  defp migration_files(repo, options, roles) do
    cond do
      options[:operation_hold] -> operation_hold_files(repo, options, roles)
      options[:maintenance] -> maintenance_files(repo, options, roles, [])
      true -> install_files(repo, options, roles)
    end
  end

  defp maintenance_files(repo, options, roles, planned) do
    if Enum.any?(
         [:operation_hold, :claims, :claim_partitions, :fact_tables, :partition_start],
         &Keyword.has_key?(options, &1)
       ),
       do: Mix.raise("--maintenance cannot be combined with install or operation-hold options")

    if is_nil(options[:role_config]), do: Mix.raise("--maintenance requires --role-config")

    path = migration_path(repo, options)
    timestamp = parse_timestamp!(options[:timestamp])

    # rule:generator-order
    for {suffix, label} <- [
          {"operation_hold", "operation-hold"},
          {"external_state", "external-state"}
        ] do
      files = predecessor_files(path, suffix, planned)

      if files == [],
        do: Mix.raise("--maintenance requires the 2.0 #{label} migration")

      if Enum.any?(files, &(Path.basename(&1) >= "#{timestamp}_")),
        do: Mix.raise("the 2.0 #{label} migration must come before maintenance")

      validate_hold_order!(suffix, path, files, planned)
    end

    if Path.wildcard(Path.join(path, "*_add_ash_onetime_maintenance.exs")) != [],
      do: Mix.raise("a maintenance upgrade migration already exists")

    file =
      Path.join(path, "#{timestamp}_add_ash_onetime_maintenance.exs")

    {file, [{file, render_maintenance_upgrade(repo, roles)}]}
  end

  defp predecessor_files(path, suffix, planned) do
    ending = "_add_ash_onetime_#{suffix}.exs"

    Path.wildcard(Path.join(path, "*#{ending}")) ++
      Enum.filter(planned, &String.ends_with?(&1, ending))
  end

  defp validate_hold_order!("external_state", path, files, planned) do
    holds = predecessor_files(path, "operation_hold", planned)

    if Enum.any?(holds, &(Path.basename(&1) >= Path.basename(hd(files)))),
      do:
        Mix.raise("the operation-hold migration must come before external-state and maintenance")
  end

  defp validate_hold_order!(_suffix, _path, _files, _planned), do: :ok

  defp operation_hold_files(repo, options, roles) do
    if options[:maintenance] && is_nil(options[:role_config]),
      do: Mix.raise("--maintenance requires --role-config")

    if Enum.any?(
         [:claims, :claim_partitions, :fact_tables, :partition_start],
         &Keyword.has_key?(options, &1)
       ),
       do: Mix.raise("--operation-hold cannot be combined with install options")

    path = migration_path(repo, options)

    if Path.wildcard(Path.join(path, "*_add_ash_onetime_operation_hold.exs")) != [],
      do: Mix.raise("an operation-hold upgrade migration already exists")

    timestamp = parse_timestamp!(options[:timestamp])
    file = Path.join(path, "#{timestamp}_add_ash_onetime_operation_hold.exs")
    hold = {file, render_operation_hold_upgrade(repo, Keyword.take(options, [:prefix]))}

    files =
      if predecessor_files(path, "external_state", []) == [] do
        external =
          Path.join(path, "#{next_timestamp(timestamp)}_add_ash_onetime_external_state.exs")

        [hold, {external, render_external_state_upgrade(repo, Keyword.take(options, [:prefix]))}]
      else
        [hold]
      end

    if options[:maintenance] do
      options =
        options
        |> Keyword.delete(:operation_hold)
        |> Keyword.put(:timestamp, timestamp |> next_timestamp() |> next_timestamp())

      {maintenance, planned} =
        maintenance_files(repo, options, roles, Enum.map(files, &elem(&1, 0)))

      {maintenance, files ++ planned}
    else
      {file, files}
    end
  end

  defp install_files(repo, options, roles) do
    hash_partitions = parse_claim_partitioning!(options)
    fact_tables = parse_fact_tables!(options[:fact_tables])
    path = migration_path(repo, options)
    refuse_existing!(path)

    timestamp = parse_timestamp!(options[:timestamp])
    partition_start = parse_partition_start!(options[:partition_start])

    render_options = Keyword.put(roles, :hash_partitions, hash_partitions)

    render_options =
      if options[:partition_start],
        do: Keyword.put(render_options, :partition_start, partition_start),
        else: render_options

    source = render(repo, render_options)
    file = Path.join(path, "#{timestamp}_install_ash_onetime.exs")

    if fact_tables == [] do
      {file, [{file, source}]}
    else
      facts_source = render_fact_tables(repo, fact_tables: fact_tables)
      facts_file = Path.join(path, "#{timestamp}_ash_onetime_context_boundary_facts.exs")
      {facts_file, [{file, source}, {facts_file, facts_source}]}
    end
  end

  @doc "Renders the install migration deterministically for explicit options."
  @spec render(module(), keyword()) :: binary()
  # The local generator selects a packaged template and appends a fixed suffix to the repo module.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render(repo, options) when is_atom(repo) and is_list(options) do
    hash_partitions = render_partitioning!(Keyword.get(options, :hash_partitions))
    partition_start = render_partition_start!(Keyword.get(options, :partition_start))
    module = Module.concat([repo, Migrations, InstallAshOnetime])
    template_name = if hash_partitions, do: "hash_partitioned.exs", else: "install.exs"

    source =
      template_name
      |> template_path()
      |> EEx.eval_file(
        module: module,
        collision_constraint: @collision_constraint,
        hash_partitions: hash_partitions,
        response_partitions: response_partitions(partition_start),
        relative_partitions: not Keyword.has_key?(options, :partition_start),
        maintenance_role: role_ref!(options[:maintenance_role]),
        status_roles: role_ref!(options[:status_roles]),
        install_prefix: Keyword.get(options, :prefix)
      )

    source
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  @doc "Renders the transactional external-claim state upgrade for an operation-hold installation."
  @spec render_external_state_upgrade(module(), keyword()) :: binary()
  # The template and migration module suffix are fixed by the local generator.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render_external_state_upgrade(repo, options) when is_atom(repo) and is_list(options) do
    "external_state.exs"
    |> template_path()
    |> EEx.eval_file(
      module: Module.concat([repo, Migrations, AddAshOnetimeExternalState]),
      install_prefix: Keyword.get(options, :prefix)
    )
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  defp next_timestamp(timestamp) do
    <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
      minute::binary-size(2), second::binary-size(2)>> = timestamp

    {:ok, instant, 0} =
      DateTime.from_iso8601("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z")

    instant |> DateTime.add(1, :second) |> Calendar.strftime("%Y%m%d%H%M%S")
  end

  @doc "Renders the reversible owner-maintenance upgrade for an operation-hold installation."
  @spec render_maintenance_upgrade(module(), keyword()) :: binary()
  # The template and migration module suffix are fixed by the local generator.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render_maintenance_upgrade(repo, options) when is_atom(repo) and is_list(options) do
    role = role_ref!(Keyword.fetch!(options, :maintenance_role))

    if is_nil(role), do: raise(ArgumentError, "maintenance_role requires a config reference")

    "maintenance.exs"
    |> template_path()
    |> EEx.eval_file(
      module: Module.concat([repo, Migrations, AddAshOnetimeMaintenance]),
      maintenance_role: role,
      status_roles: role_ref!(options[:status_roles]),
      install_prefix: Keyword.get(options, :prefix)
    )
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  if Code.ensure_loaded?(Igniter) do
    alias Igniter.Project.Config

    defp generate_with_status_roles(repo, options) do
      if options[:operation_hold] && !options[:maintenance] do
        Mix.raise("--status-role with --operation-hold requires --maintenance")
      end

      {igniter, roles} = configure_roles(Igniter.new(), options)
      {result, files} = migration_files(repo, options, roles)

      igniter =
        Enum.reduce(files, igniter, fn {file, source}, igniter ->
          Igniter.create_new_file(igniter, file, source, format?: false)
        end)

      case Igniter.do_or_dry_run(igniter, yes: true, title: "Generate AshOnetime migrations") do
        :changes_made -> result
        _ -> Mix.raise("could not write AshOnetime status role configuration and migrations")
      end
    end

    @doc false
    def configure_roles(igniter, options) do
      roles = role_options(options)

      # OptionParser repeats the key for each --status-role; Igniter collects them in
      # one list and supplies [] when none were given.
      case options |> Keyword.get_values(:status_role) |> List.flatten() do
        [] ->
          {igniter, roles}

        readers ->
          if roles[:status_roles] do
            Mix.raise("--status-role cannot be combined with --status-role-config")
          end

          readers = validate_status_roles!(readers)
          app = Igniter.Project.Application.app_name(igniter)
          config = igniter |> Igniter.Project.Application.config_path() |> Path.basename()

          configured = Config.configure(igniter, config, app, [:status_roles], readers)

          configured =
            if configured.warnings == igniter.warnings do
              configured
            else
              Igniter.add_issue(configured, "could not configure AshOnetime status roles")
            end

          {configured, Keyword.put(roles, :status_roles, {:config, app, :status_roles})}
      end
    end

    defp validate_status_roles!(roles) do
      if Enum.all?(roles, fn role ->
           is_binary(role) and byte_size(role) in 1..63 and String.valid?(role) and
             not String.contains?(role, <<0>>)
         end) do
        Enum.uniq(roles)
      else
        Mix.raise("invalid PostgreSQL status role name")
      end
    end
  else
    defp generate_with_status_roles(_repo, _options) do
      Mix.raise(
        "--status-role requires Igniter. Use --status-role-config with an existing setting"
      )
    end
  end

  defp role_options(options) do
    [
      prefix: options[:prefix],
      maintenance_role: parse_role_ref!(options[:role_config]),
      status_roles: parse_role_ref!(options[:status_role_config])
    ]
  end

  defp parse_role_ref!(nil), do: nil

  # The deployment supplies this setting when the migration runs, so the key need not exist yet.
  # Two bounded identifiers from the developer's own command line create at most two atoms.
  # sobelow_skip ["DOS.StringToAtom"]
  defp parse_role_ref!(value) do
    with [app, key] <- String.split(value, ":", parts: 2),
         true <- byte_size(app) in 1..128 and byte_size(key) in 1..128,
         true <- app =~ ~r/\A[a-z][a-z0-9_]*\z/ and key =~ ~r/\A[a-z_][a-zA-Z0-9_]*\z/ do
      {:config, String.to_atom(app), String.to_atom(key)}
    else
      _ -> Mix.raise("role config must be an OTP_APP:KEY reference")
    end
  end

  defp role_ref!(nil), do: nil
  defp role_ref!({:config, app, key} = ref) when is_atom(app) and is_atom(key), do: ref

  defp role_ref!(_ref),
    do: raise(ArgumentError, "roles require a {:config, otp_app, key} config reference")

  @doc """
  Renders the context-boundary fact-table migration deterministically for explicit
  options. Every table name is validated by
  `AshOnetime.Resource.ContextBoundary.validate_fact_table/1`; the migration creates
  each table (identity `seq`, GIN-indexed `tags`, tenant scoping, append-only trigger)
  and is reversible. Pure (no filesystem writes).
  """
  @spec render_fact_tables(module(), keyword()) :: binary()
  # The template and migration module suffix are fixed by the local generator.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render_fact_tables(repo, options) when is_atom(repo) and is_list(options) do
    fact_tables = render_fact_table_names!(Keyword.get(options, :fact_tables))
    module = Module.concat([repo, Migrations, AddAshOnetimeBoundaryFacts])

    source =
      "fact_tables.exs"
      |> template_path()
      |> EEx.eval_file(module: module, fact_tables: fact_tables)

    source
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  @doc "Renders the reversible logical-partition upgrade for an existing installation."
  @spec render_logical_partition_upgrade(module(), keyword()) :: binary()
  # The template and migration module suffix are fixed by the local generator.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render_logical_partition_upgrade(repo, options)
      when is_atom(repo) and is_list(options) do
    if options != [], do: raise(ArgumentError, "logical partition upgrade accepts no options")

    module = Module.concat([repo, Migrations, AddAshOnetimeLogicalPartitions])

    source =
      "logical_partitions.exs"
      |> template_path()
      |> EEx.eval_file(module: module)

    source
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  @doc """
  Renders the reversible operation-hold upgrade for an existing plain or hash-partitioned
  installation. Adds and validates the hold constraint, concurrently builds cleanup and
  release indexes (attaching child indexes for hash claims), recovers invalid builds, and
  replaces the delete guard and cleanup function. Accepts no rendering options.
  """
  @spec render_operation_hold_upgrade(module(), keyword()) :: binary()
  # The template and migration module suffix are fixed by the local generator.
  # sobelow_skip ["RCE.EEx", "DOS.ModuleConcat"]
  def render_operation_hold_upgrade(repo, options) when is_atom(repo) and is_list(options) do
    if options != [], do: raise(ArgumentError, "operation hold upgrade accepts no options")

    "operation_hold.exs"
    |> template_path()
    |> EEx.eval_file(module: Module.concat([repo, Migrations, AddAshOnetimeOperationHold]))
    |> Code.format_string!()
    |> IO.iodata_to_binary()
  end

  defp parse_repo!(nil), do: Mix.raise("--repo is required")

  defp parse_repo!(repo_name) do
    repo = Module.safe_concat(String.split(repo_name, ".", trim: true))

    if Code.ensure_loaded?(repo) and function_exported?(repo, :config, 0) do
      repo
    else
      Mix.raise("repo #{repo_name} is not available")
    end
  rescue
    ArgumentError -> Mix.raise("repo #{repo_name} is not available")
  end

  defp parse_claim_partitioning!(options) do
    case {options[:claims], options[:claim_partitions]} do
      {nil, nil} -> nil
      {"plain", nil} -> nil
      {"hash", count} when is_integer(count) -> validate_partition_count!(count)
      {"hash", nil} -> Mix.raise("--claims hash requires --claim-partitions")
      {nil, _count} -> Mix.raise("--claim-partitions requires --claims hash")
      {_other, _count} -> Mix.raise("--claims must be hash when provided")
    end
  end

  defp parse_fact_tables!(nil), do: []

  defp parse_fact_tables!(names) when is_binary(names) do
    case names |> String.split(",", trim: true) |> Enum.map(&validate_fact_table!/1) do
      [] -> Mix.raise("--fact-tables requires at least one table name")
      tables -> Enum.uniq(tables)
    end
  end

  defp validate_fact_table!(name) do
    case ContextBoundary.validate_fact_table(name) do
      {:ok, validated} -> validated
      {:error, message} -> Mix.raise("fact table name #{inspect(name)} is invalid: #{message}")
    end
  end

  defp render_fact_table_names!(nil), do: raise(ArgumentError, "fact_tables option is required")

  defp render_fact_table_names!(names) when is_list(names) and names != [] do
    Enum.map(names, &validate_fact_table!/1)
  end

  defp render_fact_table_names!(_names),
    do: raise(ArgumentError, "fact_tables must be a nonempty list of table names")

  defp validate_partition_count!(count)
       when count >= 2 and count <= 64 and Bitwise.band(count, count - 1) == 0,
       do: count

  defp validate_partition_count!(_count) do
    Mix.raise("--claim-partitions must be a power of two from 2 through 64")
  end

  defp migration_path(repo, options) do
    options[:migrations_path] ||
      if options[:tenants] do
        repo.config()[:tenant_migrations_path] ||
          Path.join(source_repo_priv(repo), "tenant_migrations")
      else
        repo.config()[:migrations_path] || Path.join(source_repo_priv(repo), "migrations")
      end
  end

  defp source_repo_priv(repo) do
    config = repo.config()
    priv = config[:priv] || "priv/#{repo |> Module.split() |> List.last() |> Macro.underscore()}"
    app = Keyword.fetch!(config, :otp_app)
    Path.join(Mix.Project.deps_paths()[app] || File.cwd!(), priv)
  end

  defp refuse_existing!(path) do
    if Path.wildcard(Path.join(path, "*_install_ash_onetime.exs")) != [] do
      Mix.raise("an ash_onetime install migration already exists in #{path}")
    end
  end

  defp response_partitions(today) do
    first = Date.beginning_of_month(today)

    for offset <- 0..12 do
      from = shift_month(first, offset)
      to = shift_month(first, offset + 1)

      %{
        name: "ash_onetime_response_payloads_#{from.year}_#{pad(from.month)}",
        from: from,
        to: to
      }
    end
  end

  defp parse_partition_start!(nil), do: Date.beginning_of_month(Date.utc_today())

  defp parse_partition_start!(value) do
    case Date.from_iso8601(value) do
      {:ok, %Date{day: 1} = date} -> date
      _error -> Mix.raise("--partition-start must be the first day of a month")
    end
  end

  defp render_partition_start!(nil), do: Date.beginning_of_month(Date.utc_today())
  defp render_partition_start!(%Date{day: 1} = date), do: date
  defp render_partition_start!(_date), do: raise(ArgumentError, "invalid partition start")

  defp render_partitioning!(nil), do: nil
  defp render_partitioning!(count), do: validate_partition_count!(count)

  defp shift_month(date, offset) do
    month_index = date.year * 12 + date.month - 1 + offset
    Date.new!(div(month_index, 12), rem(month_index, 12) + 1, 1)
  end

  defp template_path(name) do
    :ash_onetime
    |> :code.priv_dir()
    |> to_string()
    |> Path.join("templates/migrations/#{name}")
  end

  defp parse_timestamp!(nil), do: timestamp()

  defp parse_timestamp!(value) when is_binary(value) do
    with [_, year, month, day, hour, minute, second] <-
           Regex.run(~r/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})$/, value),
         {year, ""} <- Integer.parse(year),
         {month, ""} <- Integer.parse(month),
         {day, ""} <- Integer.parse(day),
         {hour, ""} <- Integer.parse(hour),
         {minute, ""} <- Integer.parse(minute),
         {second, ""} <- Integer.parse(second),
         {:ok, _date} <- Date.new(year, month, day),
         {:ok, _time} <- Time.new(hour, minute, second) do
      value
    else
      _invalid -> Mix.raise("--timestamp must be a valid UTC YYYYMMDDHHMMSS value")
    end
  end

  @doc false
  def timestamp do
    {{year, month, day}, {hour, minute, second}} = :calendar.universal_time()

    Enum.map_join([year, month, day, hour, minute, second], &pad/1)
  end

  defp pad(integer), do: integer |> Integer.to_string() |> String.pad_leading(2, "0")
end
