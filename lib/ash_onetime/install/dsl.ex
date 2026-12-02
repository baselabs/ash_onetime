# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Install.Dsl do
  @moduledoc false

  @config {:tuple, [{:in, [:config]}, :atom, :atom]}
  @role {:or, [:string, @config]}
  @duration {:tuple, [:pos_integer, {:in, [:second, :minute, :hour, :day]}]}

  @install %Spark.Dsl.Section{
    name: :install,
    describe: "Declares the Repo, schemas and database roles for a store.",
    schema: [
      repo: [type: {:or, [:atom, @config]}, required: true, doc: "Ecto Repo or config reference."],
      prefix: [type: :string, doc: "One explicit schema."],
      prefixes: [type: :mfa, doc: "Callback returning the current list of schemas."],
      maintenance_role: [type: @role, required: true, doc: "Role allowed to run maintenance."],
      status_roles: [
        type: {:or, [{:list, @role}, @config]},
        default: [],
        doc: "Additional roles allowed to read maintenance status."
      ]
    ]
  }

  @maintenance %Spark.Dsl.Section{
    name: :maintenance,
    describe: "Declares scheduling, work bounds and admission deadlines.",
    schema: [
      runner: [type: {:in, [:oban, :external]}, required: true, doc: "Maintenance scheduler."],
      oban_instance: [type: :atom, default: Oban, doc: "Name of the local Oban instance."],
      every: [type: @duration, default: {1, :hour}, doc: "Expected interval between runs."],
      overdue_after: [type: @duration, doc: "Readiness threshold. Defaults to twice every."],
      refuse_after: [type: @duration, default: {7, :day}, doc: "Admission refusal threshold."],
      months_ahead: [type: :pos_integer, default: 6, doc: "Forward months to maintain."],
      minimum_window: [
        type: {:tuple, [:pos_integer, {:in, [:month]}]},
        default: {1, :month},
        doc: "Optional higher minimum partition window."
      ],
      batch_size: [type: :pos_integer, default: 500, doc: "Maximum rows per routine."],
      partition_limit: [type: :pos_integer, default: 8, doc: "Maximum partitions to prune."],
      reap_after: [type: @duration, default: {7, :day}, doc: "Minimum processing claim age."],
      run_timeout_ms: [
        type: :pos_integer,
        default: 65_000,
        doc: "Run budget per schema in milliseconds."
      ],
      status_timeout_ms: [
        type: :pos_integer,
        default: 65_000,
        doc: "Status read budget per schema in milliseconds."
      ]
    ]
  }

  use Spark.Dsl.Extension, sections: [@install, @maintenance], verifiers: [__MODULE__]

  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @behaviour Verifier

  @impl Verifier
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    case AshOnetime.Install.validate(dsl_state) do
      :ok ->
        :ok

      {:error, message} ->
        {:error, DslError.exception(module: module, path: [:maintenance], message: message)}
    end
  end
end
