# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.MixProject do
  use Mix.Project

  @version "2.0.0-dev"
  @source_url "https://github.com/baselabs/ash_onetime"

  def project do
    [
      app: :ash_onetime,
      version: @version,
      # Elixir requirement — the PUBLIC support window, not a build pin: `~> 1.20`
      # admits >= 1.20.0 and < 2.0.0. The compatibility evidence below names
      # the exact runtime exercised; this requirement is not a build pin.
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      lockfile: lockfile(),
      description: description(),
      package: package(),
      docs: &docs/0,
      dialyzer: [plt_add_apps: [:ecto_sql, :ex_unit, :mix, :oban, :plug, :igniter]],
      test_paths: ["test"],
      test_ignore_filters: [&String.starts_with?(&1, "test/compile_fixtures/")]
    ]
  end

  def application do
    [mod: {AshOnetime.Application, []}, extra_applications: [:crypto, :logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:ash, ash_requirement()},
      # Security floors (ADR 0004): AshPostgres 2.15.2 fixes tenant-isolation issues;
      # AshSql 0.8.6 fixes query-cache security. AshPostgres owns AshSql startup,
      # so ash_sql stays runtime: false.
      # rule:deps-ash-postgres-floor
      {:ash_postgres, "~> 2.15 and >= 2.15.2"},
      # rule:deps-ash-sql-floor
      {:ash_sql, "~> 0.8 and >= 0.8.6", runtime: false},
      {:spark, "~> 2.7"},
      {:ecto_sql, "~> 3.14"},
      # Postgrex 0.22.4 fixes stream comment escaping (EEF-CVE-2026-66838).
      # rule:deps-postgrex-floor
      {:postgrex, "~> 0.22 and >= 0.22.4"},
      # DBConnection 2.10.3 hardens stream logging (EEF-CVE-2026-133555).
      # Postgrex and Ecto SQL already start DBConnection.
      # rule:deps-db-connection-floor
      {:db_connection, "~> 2.10 and >= 2.10.3", runtime: false},
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.4"},
      # Optional integrations are host-owned: the host declares and starts them.
      # runtime: false keeps them out of ash_onetime's runtime application list.
      # Their presence must not add a runtime dependency for other consumers.
      # Ash requires stream_data in every environment, so it stays resolvable there.
      # It is used for property tests and excluded from runtime applications.
      # Plug 1.20.4 fixes multipart length accounting (EEF-CVE-2026-120287).
      # rule:deps-plug-floor
      {:plug, "~> 1.20 and >= 1.20.4", optional: true, runtime: false},
      {:oban, "~> 2.23", optional: true, runtime: false},
      # rule:deps-igniter-floor
      # rule:deps-optional-runtime
      {:igniter, "~> 0.8 and >= 0.8.4", optional: true, runtime: false},
      # Optional Mint constrains the Igniter HTTP closure without adding HTTP to core.
      # Mint 1.10.2 fixes HTTP/2 memory exhaustion and HTTP/1 response smuggling.
      # Consumers retain the patched 1.10 line; the development lock uses current 1.x.
      # rule:deps-mint-floor
      {:mint, "~> 1.10 and >= 1.10.2", optional: true, runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_check, "~> 0.17", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:simple_sat, "~> 0.1 and >= 0.1.1", only: :test, runtime: false},
      {:stream_data, "~> 1.4", runtime: false}
    ]
  end

  # Consumer Ash support is >= 3.38.1 and < 4.0.0 (security floors: ADR 0004).
  # ASH_ONETIME_ASH_VERSION may pin only a plain release inside that range;
  # latest or unset preserves the floating consumer requirement.
  # rule:mixpin-ash-floor
  @ash_floor "3.38.1"

  def consumer_ash_requirement, do: ">= #{@ash_floor} and < 4.0.0"

  defp ash_requirement do
    case System.get_env("ASH_ONETIME_ASH_VERSION") do
      version when version in [nil, "", "latest"] -> consumer_ash_requirement()
      version -> pinned_ash_requirement(version)
    end
  end

  # Each Ash cell CI runs has its own committed lock, so every fetch is --check-locked:
  # mix.lock for the floating requirement and locks/ash-floor/mix.lock for the declared floor.
  # Each is resolved with mix deps.get where mix.exs changes and committed with it; the Work
  # workflow's lock job only checks and audits them. Neither is written by hand.
  defp lockfile do
    if System.get_env("ASH_ONETIME_ASH_VERSION") == @ash_floor,
      do: "locks/ash-floor/mix.lock",
      else: "mix.lock"
  end

  defp pinned_ash_requirement(version) do
    with {:ok, parsed} <- Version.parse(version),
         true <- parsed.pre == [],
         true <- is_nil(parsed.build),
         true <- Version.compare(parsed, @ash_floor) != :lt,
         true <- Version.compare(parsed, "4.0.0") == :lt do
      "== #{version}"
    else
      _ ->
        Mix.raise("""
        ASH_ONETIME_ASH_VERSION must be a plain release version inside the published \
        Ash range >= #{@ash_floor} and < 4.0.0 (no pre-release or build-metadata \
        suffix — SemVer orders them inside the range while Hex would never resolve \
        them for the floating requirement), or "latest"/unset for the floating \
        requirement; got: #{inspect(version)}. Unset the variable or pin an in-range \
        release version — publishing with an out-of-range pin exported would freeze \
        a wrong exact requirement into the package.\
        """)
    end
  end

  defp description do
    "An Ash extension for explicit idempotency and one-time nonce semantics"
  end

  defp package do
    [
      files: [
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
      ],
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      maintainers: ["Russ Palermo"],
      keywords: ["ash", "idempotency", "nonce", "anti-replay", "replay-protection"]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url_pattern: docs_source_url_pattern(),
      source_url: @source_url,
      extras: [
        {"README.md", title: "Home"},
        "documentation/tutorials/get-started-with-ash-onetime.md",
        {"documentation/livebooks/idempotency.livemd", filename: "idempotency-livebook"},
        {"documentation/livebooks/nonces.livemd", filename: "nonces-livebook"},
        {"documentation/livebooks/external-recovery.livemd",
         filename: "external-recovery-livebook"},
        {"documentation/livebooks/context-boundary.livemd",
         filename: "context-boundary-livebook"},
        "documentation/topics/about/what-is-ash-onetime.md",
        "documentation/topics/about/faq.md",
        "documentation/topics/strategies/idempotency.md",
        "documentation/topics/strategies/one-time-nonces.md",
        "documentation/topics/strategies/tokens.md",
        "documentation/topics/strategies/replay.md",
        "documentation/topics/admission/context-boundary.md",
        "documentation/topics/admission/transaction-owned-admission.md",
        "documentation/topics/admission/external-effects.md",
        "documentation/topics/admission/custom-lifecycle.md",
        "documentation/topics/operations/operations.md",
        "documentation/topics/operations/maintenance.md",
        "documentation/topics/operations/row-level-security.md",
        "documentation/topics/operations/telemetry.md",
        "documentation/topics/operations/upgrading.md",
        "documentation/topics/security/security-model.md",
        "documentation/topics/security/compatibility-and-security-floors.md",
        "documentation/how-to/integration-recipes.md",
        "documentation/how-to/payment-idempotency.md",
        "documentation/how-to/webhook-deduplication.md",
        "documentation/how-to/single-use-redemption-links.md",
        "documentation/how-to/transactional-outbox.md",
        "documentation/how-to/phoenix.md",
        "documentation/how-to/operational-runbooks.md",
        "documentation/reference/resource-dsl.md",
        {"documentation/dsls/DSL-AshOnetime.Resource.md",
         search_data: Spark.Docs.search_data_for(AshOnetime.Resource)},
        {"documentation/dsls/DSL-AshOnetime.Install.md",
         search_data: Spark.Docs.search_data_for(AshOnetime.Install.Dsl)},
        "documentation/reference/errors.md",
        "usage-rules.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "SECURITY.md"
      ],
      groups_for_extras: [
        Tutorials: ~r"^documentation/(tutorials|livebooks)/",
        Overview: ~r"^documentation/topics/about/",
        Strategies: ~r"^documentation/topics/strategies/",
        Admission: ~r"^documentation/topics/admission/",
        Operations: ~r"^documentation/topics/operations/",
        Security: ~r"^documentation/topics/security/",
        "How-to": ~r"^documentation/how-to/",
        Reference: ~r"^(documentation/(reference|dsls)/|usage-rules\.md$)",
        About: ["CHANGELOG.md", "CONTRIBUTING.md", "SECURITY.md"]
      ],
      groups_for_modules: [
        Admission: [
          AshOnetime,
          AshOnetime.Error,
          AshOnetime.Fingerprint,
          AshOnetime.KeySource,
          AshOnetime.Scope,
          AshOnetime.Transaction,
          AshOnetime.Boundary,
          AshOnetime.Boundary.Change,
          AshOnetime.Boundary.Query
        ],
        "Resource declarations": [
          AshOnetime.Resource,
          AshOnetime.Resource.Info,
          AshOnetime.Resource.ContextBoundary,
          AshOnetime.Resource.Protection,
          AshOnetime.Resource.Recovery,
          AshOnetime.Resource.Response,
          AshOnetime.ReplaySafety,
          AshOnetime.Hold,
          AshOnetime.Changes.ReleaseHold
        ],
        "Responses and delivery": [
          AshOnetime.Cache,
          AshOnetime.Cache.Entry,
          AshOnetime.Cache.Ets,
          AshOnetime.Cache.None,
          AshOnetime.Codec,
          AshOnetime.Codec.ActionResult,
          AshOnetime.Codec.JSON,
          AshOnetime.Codec.Resource,
          AshOnetime.Delivery,
          AshOnetime.Producer,
          AshOnetime.ResponseClassifier
        ],
        "External recovery": [
          AshOnetime.ExternalEffect,
          AshOnetime.Recovery,
          AshOnetime.Recovery.Page,
          AshOnetime.Recovery.Pending,
          AshOnetime.Recovery.Result,
          AshOnetime.Recovery.Run,
          AshOnetime.RecoveryContext,
          AshOnetime.RecoveryInput
        ],
        "Tokens and verification": [
          AshOnetime.Canonical,
          AshOnetime.Clock,
          AshOnetime.KeyCustody,
          AshOnetime.KeyCustody.Conformance,
          AshOnetime.KeyCustody.Local,
          AshOnetime.KeyCustody.Local.Material,
          AshOnetime.Signer,
          AshOnetime.Signer.Ed25519,
          AshOnetime.Signer.HMAC,
          AshOnetime.Token,
          AshOnetime.Verified,
          AshOnetime.Verifier,
          AshOnetime.Window
        ],
        Integrations: [
          AshOnetime.Plug,
          AshOnetime.Telemetry,
          AshOnetime.Oban,
          AshOnetime.Oban.MaintenanceWorker,
          AshOnetime.Test
        ],
        Maintenance: [
          AshOnetime.Install,
          AshOnetime.Maintenance,
          AshOnetime.Maintenance.Report,
          AshOnetime.Maintenance.Status
        ]
      ]
    ]
  end

  defp docs_source_url_pattern do
    with true <- File.exists?(".git"),
         git when is_binary(git) <- System.find_executable("git"),
         {sha, 0} <- System.cmd(git, ["rev-parse", "--verify", "HEAD"]) do
      "#{@source_url}/blob/#{String.trim(sha)}/%{path}#L%{line}"
    else
      _ -> nil
    end
  end
end
