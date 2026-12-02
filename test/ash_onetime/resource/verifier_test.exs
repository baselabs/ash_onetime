# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Resource.VerifierTest do
  use ExUnit.Case, async: true

  import Spark.Test

  alias AshOnetime.Resource.Info
  alias AshOnetime.Test.Support.Resource
  alias Spark.Error.DslError

  @tag wrapper_protection_mutation: true
  test "postcompile verifier accepts exact normalized wrapper protection" do
    assert {:module, AshOnetime.Resource.Verifier} =
             Code.ensure_loaded(AshOnetime.Resource.Verifier)

    assert function_exported?(AshOnetime.Resource.Verifier, :verify, 1)
    assert length(Info.protections(Resource)) == 2

    protection = Info.protection(Resource, :charge)
    change = Resource |> Ash.Resource.Info.action(:charge) |> Map.fetch!(:changes) |> List.first()

    assert %Ash.Resource.Change{change: {AshOnetime.Change, opts}} = change
    assert opts[:protection] == protection
  end

  defmodule DropIndex do
    use Spark.Dsl.Transformer

    alias Spark.Dsl.Transformer

    @impl true
    def after?(transformer), do: transformer == AshOnetime.Resource.Transformer

    @impl true
    def transform(dsl_state) do
      index = %{ordered: [], by_action: %{}}
      {:ok, Transformer.persist(dsl_state, :ash_onetime_protections, index)}
    end
  end

  defmodule InvalidIndex do
    use Spark.Dsl.Extension, transformers: [DropIndex]
  end

  test "verifier rejects a resource missing its persisted protection index" do
    assert_dsl_error %DslError{path: [:onetime]} do
      defmodule MissingIndexResource do
        use Ash.Resource,
          domain: nil,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshOnetime.Resource, InvalidIndex]

        postgres do
          table "ash_onetime_dsl_examples"
          repo AshOnetime.TestRepo
        end

        attributes do
          uuid_primary_key :id
        end

        actions do
          action :redeem, :atom do
            argument :proof, :string
            transaction? true
            run AshOnetime.Test.Support.GenericRun
          end
        end

        onetime do
          protect :redeem do
            strategy :one_time_nonce
            scope([{:static, "tenant"}])
            key({:verified, :proof, AshOnetime.Test.Support.Verifier})
            window(max_age: 60, clock_skew: 5)
          end
        end
      end
    end
  end
end
