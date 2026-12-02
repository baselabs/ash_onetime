# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Maintenance.Report do
  @moduledoc "Records the outcome of a maintenance pass by schema and step."

  alias AshOnetime.Error

  @enforce_keys [:install, :started_at, :finished_at, :schemas]
  defstruct [:install, :started_at, :finished_at, :error, :schemas]

  @type step :: %{
          step: :roll | :cleanup | :reap | :prune,
          outcome: :ok | :skipped | {:error, Error.t()},
          counts: %{atom() => non_neg_integer()},
          refusals: %{atom() => non_neg_integer()},
          duration: non_neg_integer()
        }

  @type t :: %__MODULE__{
          install: module(),
          started_at: DateTime.t(),
          finished_at: DateTime.t(),
          schemas: [%{prefix: String.t(), steps: [step()]}],
          error: Error.t() | nil
        }
end
