# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

for partitioning <- [nil, 2] do
  defmodule Module.concat(
              AshOnetime.ExternalState.FactRoutineAttributesTest,
              "Claims#{partitioning || "Plain"}"
            ) do
    use AshOnetime.Test.ExternalStateCase, async: false
    alias AshOnetime.Test.SchemaFixture
    @moduletag hash_partitions: partitioning
    @moduletag install_in_test: true

    for {rule, name} <- [
          {"facts-tags-search-path", "ash_onetime_fact_tags_valid"},
          {"facts-append-only-search-path", "ash_onetime_fact_append_only"}
        ] do
      @name name
      @tag [
        {String.to_atom("enforcement_" <> String.replace(rule, "-", "_") <> "_mutation"), true}
      ]
      test "#{partitioning || "plain"}: #{@name} fixes #{rule}", c do
        assert :ok = SchemaFixture.install!(c, "inventory_facts")

        settings =
          SQL.query!(
            c.owner_repo,
            "SELECT proconfig FROM pg_proc WHERE pronamespace=$1::text::regnamespace AND proname=$2",
            [q(c.schema), @name]
          ).rows

        assert settings == [[["search_path=pg_catalog, pg_temp"]]]
      end
    end
  end
end
