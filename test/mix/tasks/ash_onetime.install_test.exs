# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.InstallTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: GenerateMigrations
  alias Mix.Tasks.AshOnetime.Install

  @timestamp "20260804000000"
  @partition_start ~D[2026-08-01]

  test "installer requires an explicit repository" do
    assert Install.info([], nil).required == [:repo]
  end

  test "installer imports formatting, wires selected optional dependencies, and reuses generator source" do
    igniter =
      test_project(
        files: %{
          "lib/test/repo.ex" => """
          defmodule Test.Repo do
            use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
          end
          """
        }
      )
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start),
        "--with-plug",
        "--with-oban",
        "--role-config",
        "test:maintenance_role",
        "--status-role-config",
        "test:status_roles"
      ])

    assert igniter.issues == []

    formatter = source!(igniter, ".formatter.exs")
    mix = source!(igniter, "mix.exs")
    migration_path = "priv/repo/migrations/#{@timestamp}_install_ash_onetime.exs"
    migration = source!(igniter, migration_path)

    assert formatter =~ "import_deps: [:ash_onetime]"
    assert mix =~ ~s({:plug, "~> 1.20 and >= 1.20.4"})
    assert mix =~ ~s({:oban, "~> 2.23"})

    rendered =
      GenerateMigrations.render(Test.Repo,
        partition_start: @partition_start,
        hash_partitions: nil,
        maintenance_role: {:config, :test, :maintenance_role},
        status_roles: {:config, :test, :status_roles}
      )

    assert Code.string_to_quoted!(migration) == Code.string_to_quoted!(rendered)

    refute migration =~ "SECRET"
    refute migration =~ "provider"

    rerun =
      igniter
      |> apply_igniter!()
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start),
        "--with-plug",
        "--with-oban",
        "--role-config",
        "test:maintenance_role",
        "--status-role-config",
        "test:status_roles"
      ])

    assert diff(rerun) == ""
  end

  test "installer writes explicit status roles into application configuration" do
    igniter =
      test_project()
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--timestamp",
        @timestamp,
        "--status-role",
        "first_status",
        "--status-role",
        "second_status"
      ])

    assert igniter.issues == []
    migration = source!(igniter, "priv/repo/migrations/#{@timestamp}_install_ash_onetime.exs")
    refute migration =~ "first_status"
    refute migration =~ "second_status"
    assert migration =~ "@status_roles_config {:config, :test, :status_roles}"
    config = source!(igniter, "config/config.exs")
    assert config =~ "status_roles"
    assert config =~ ~s|["first_status", "second_status"]|
  end

  test "migration rendering is byte-deterministic for identical inputs" do
    options = [partition_start: @partition_start, hash_partitions: 4]

    assert GenerateMigrations.render(Test.Repo, options) ==
             GenerateMigrations.render(Test.Repo, options)
  end

  test "installer wires the extension and scaffolds an onetime block into the named resource" do
    igniter =
      test_project(
        files: %{
          "lib/test/repo.ex" => """
          defmodule Test.Repo do
            use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
          end
          """,
          "lib/test/charge.ex" => """
          defmodule Test.Charge do
            use Ash.Resource,
              domain: Test.Domain,
              data_layer: AshPostgres.DataLayer

            attributes do
              uuid_primary_key :id
            end
          end
          """
        }
      )
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--resource",
        "Test.Charge",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert igniter.issues == []

    charge = source!(igniter, "lib/test/charge.ex")

    assert charge =~ "extensions: [AshOnetime.Resource]"
    assert charge =~ "onetime do"
  end

  test "installer --resource is idempotent across re-runs" do
    igniter =
      test_project(
        files: %{
          "lib/test/repo.ex" => """
          defmodule Test.Repo do
            use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
          end
          """,
          "lib/test/charge.ex" => """
          defmodule Test.Charge do
            use Ash.Resource,
              domain: Test.Domain,
              data_layer: AshPostgres.DataLayer

            attributes do
              uuid_primary_key :id
            end
          end
          """
        }
      )
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--resource",
        "Test.Charge",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert igniter.issues == []

    rerun =
      igniter
      |> apply_igniter!()
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--resource",
        "Test.Charge",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert diff(rerun) == ""
  end

  test "installer --resource fails loudly when the named resource is absent" do
    igniter =
      test_project(
        files: %{
          "lib/test/repo.ex" => """
          defmodule Test.Repo do
            use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
          end
          """
        }
      )
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--resource",
        "Test.Nonexistent",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert Enum.any?(igniter.issues, &(&1 =~ "Test.Nonexistent"))
  end

  test "installer --resource fails loudly when the named module is not an Ash.Resource" do
    igniter =
      test_project(
        files: %{
          "lib/test/repo.ex" => """
          defmodule Test.Repo do
            use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres
          end
          """,
          "lib/test/domain.ex" => """
          defmodule Test.Domain do
            use Ash.Domain
          end
          """
        }
      )
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--resource",
        "Test.Domain",
        "--timestamp",
        @timestamp,
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert Enum.any?(igniter.issues, &(&1 =~ "Ash.Resource"))

    # A non-resource must not be touched: no stray extension, no stray onetime block.
    domain = source!(igniter, "lib/test/domain.ex")

    refute domain =~ "extensions:"
    refute domain =~ "onetime do"
  end

  test "installer rejects invalid partition boundaries and calendar timestamps" do
    invalid_partition =
      test_project()
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--timestamp",
        @timestamp,
        "--partition-start",
        "2026-08-02"
      ])

    assert Enum.any?(invalid_partition.issues, &(&1 =~ "first day of a month"))

    invalid_timestamp =
      test_project()
      |> Igniter.compose_task("ash_onetime.install", [
        "--repo",
        "Test.Repo",
        "--timestamp",
        "20260230000000",
        "--partition-start",
        Date.to_iso8601(@partition_start)
      ])

    assert Enum.any?(invalid_timestamp.issues, &(&1 =~ "valid UTC YYYYMMDDHHMMSS"))
  end

  defp source!(igniter, path) do
    igniter.rewrite
    |> Rewrite.source!(path)
    |> Rewrite.Source.get(:content)
  end
end
