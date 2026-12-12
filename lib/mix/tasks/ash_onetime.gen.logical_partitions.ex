# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshOnetime.Gen.LogicalPartitions do
  @moduledoc """
  Generates the reversible logical-partition upgrade for an existing `ash_onetime` install.

  See [Upgrades](../../../documentation/topics/operations/upgrading.md).

      mix ash_onetime.gen.logical_partitions --repo MyApp.Repo

  Existing claims and payloads are backfilled into the `global` partition. The generated down
  migration refuses while any non-global row exists, so rollback cannot merge distinct locator
  authorities. Use `--prefix` for a fixed install schema when the migration journal
  is in a different schema.
  """

  use Mix.Task

  alias Mix.Tasks.AshOnetime.Gen.Migrations, as: GenerateMigrations

  @shortdoc "Generates the logical-partition upgrade migration"

  @impl Mix.Task
  def run(arguments), do: GenerateMigrations.generate_logical_partitions(arguments)
end
