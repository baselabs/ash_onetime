# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.Migration do
  @moduledoc false

  alias AshOnetime.Test.{Postgres, RealConnection, Repo}
  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: GenerateMigrations

  def assert_isolated_database! do
    %{rows: [[database, port, server_version]]} =
      SQL.query!(
        Repo,
        "SELECT current_database(), current_setting('port'), current_setting('server_version')",
        []
      )

    # The connected server listens either on the URL's own port (a native
    # install) or on 5432 behind the declared engine's loopback host port
    # mapping. Anything else means the Repo is not talking
    # to the dedicated instance.
    url_port =
      Application.fetch_env!(:ash_onetime, Repo)[:url]
      |> URI.parse()
      |> Map.fetch!(:port)

    unless database == "ash_onetime_test" and port in [Integer.to_string(url_port), "5432"] and
             String.starts_with?(server_version, "#{Postgres.contract().major}.") do
      raise "database isolation check failed"
    end

    :ok
  end

  def with_sql(up_sql, down_sql, callback) when is_function(callback, 0) do
    SQL.query!(Repo, up_sql, [])

    try do
      callback.()
    after
      SQL.query!(Repo, down_sql, [])
    end
  end

  def role_config(role) do
    key = :"test_maintenance_role_#{System.unique_integer([:positive])}"
    Application.put_env(:ash_onetime, key, role)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:ash_onetime, key) end)
    {:config, :ash_onetime, key}
  end

  def install_generated!(options \\ []) do
    unique = Ecto.UUID.generate() |> String.replace("-", "")
    schema = "ash_onetime_test_#{unique}"
    temporary = Path.join(System.tmp_dir!(), "ash_onetime_migration_#{unique}")
    migrations = Path.join(temporary, "migrations")

    arguments =
      ["--repo", inspect(Repo), "--migrations-path", migrations] ++
        if options[:claims] == :hash do
          ["--claims", "hash", "--claim-partitions", Integer.to_string(options[:partitions] || 4)]
        else
          []
        end

    Mix.Task.reenable("ash_onetime.gen.migrations")
    GenerateMigrations.run(arguments)
    [path] = Path.wildcard(Path.join(migrations, "*_install_ash_onetime.exs"))
    module = compile!(path)
    version = path |> Path.basename() |> String.slice(0, 14) |> String.to_integer()

    with_named_repo(fn ->
      Sandbox.mode(Repo, :auto)

      try do
        SQL.query!(Repo, ~s(CREATE SCHEMA "#{schema}"), [])

        for _round <- 1..2 do
          :ok = Ecto.Migrator.up(Repo, version, module, prefix: schema, log: false)
          :ok = Ecto.Migrator.down(Repo, version, module, prefix: schema, log: false)
        end

        :ok = Ecto.Migrator.up(Repo, version, module, prefix: schema, log: false)
      after
        Sandbox.mode(Repo, :manual)
      end
    end)

    %{schema: schema, module: module, version: version, path: path, temporary: temporary}
  end

  def with_runtime_connection(schema, callback) do
    role = "doctor_runtime_#{System.unique_integer([:positive])}"
    password = Base.encode16(:crypto.strong_rand_bytes(24))

    RealConnection.with_connection(fn ->
      SQL.query!(
        Repo,
        ~s|CREATE ROLE "#{role}" LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD '#{password}'|,
        []
      )
    end)

    try do
      RealConnection.with_connection(fn ->
        SQL.query!(Repo, ~s|GRANT USAGE ON SCHEMA "#{schema}" TO "#{role}"|, [])

        SQL.query!(
          Repo,
          ~s|GRANT SELECT ON "#{schema}".ash_onetime_idempotency_claims,"#{schema}".ash_onetime_effect_outcomes TO "#{role}"|,
          []
        )
      end)

      url =
        Application.fetch_env!(:ash_onetime, Repo)[:url]
        |> URI.parse()
        |> Map.put(:userinfo, role <> ":" <> password)
        |> URI.to_string()

      {:ok, runtime} =
        Repo.start_link(name: nil, url: url, pool: DBConnection.ConnectionPool, pool_size: 1)

      Process.unlink(runtime)
      previous = Repo.put_dynamic_repo(runtime)

      try do
        [[false, false]] =
          SQL.query!(
            runtime,
            "SELECT rolsuper,rolbypassrls FROM pg_roles WHERE rolname=session_user",
            []
          ).rows

        callback.()
      after
        Repo.put_dynamic_repo(previous)
        GenServer.stop(runtime)
      end
    after
      RealConnection.with_connection(fn ->
        SQL.query!(Repo, ~s|DROP OWNED BY "#{role}"|, [])
        SQL.query!(Repo, ~s|DROP ROLE "#{role}"|, [])
      end)
    end
  end

  def uninstall_generated!(installation) do
    # Every generated install migration has the same module name, so another installation's
    # uninstall may have unloaded it; load this installation's own file again.
    if not Code.ensure_loaded?(installation.module), do: compile!(installation.path)

    with_named_repo(fn ->
      Sandbox.mode(Repo, :auto)

      try do
        # These are this fixture's rows. Remove them before exercising native DOWN;
        # unresolved external claims correctly prohibit a production rollback.
        SQL.query!(
          Repo,
          ~s(TRUNCATE TABLE "#{installation.schema}".ash_onetime_idempotency_claims, "#{installation.schema}".ash_onetime_nonce_claims, "#{installation.schema}".ash_onetime_response_payloads CASCADE),
          []
        )

        _result =
          Ecto.Migrator.down(Repo, installation.version, installation.module,
            prefix: installation.schema,
            log: false
          )

        SQL.query!(Repo, ~s(DROP SCHEMA IF EXISTS "#{installation.schema}" CASCADE), [])
      after
        Sandbox.mode(Repo, :manual)
      end
    end)

    :code.purge(installation.module)
    :code.delete(installation.module)
    File.rm_rf!(installation.temporary)
    :ok
  end

  # Installs and uninstalls run through the sandboxed named Repo, whatever dynamic Repo the
  # calling test selected.
  defp with_named_repo(callback) do
    previous = Repo.put_dynamic_repo(Repo)

    try do
      callback.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  # Every generated install migration is the same module; each installation compiles its
  # own file, and the redefinition is expected.
  defp compile!(path) do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      [{module, _bytecode}] = Code.compile_file(path)
      module
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end
end
