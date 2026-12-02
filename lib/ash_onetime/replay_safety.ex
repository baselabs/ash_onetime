# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.ReplaySafety do
  @moduledoc """
  Declaration for lifecycle callbacks that are safe during stored-result replay.

  See [Custom lifecycle callbacks](../../documentation/topics/admission/custom-lifecycle.md).
  """

  @type mode :: :pure | :replay_aware
  @type capabilities :: %{
          notifications: boolean(),
          effects: boolean(),
          around_action: boolean(),
          marker: :unused | :consumed
        }
  @callback replay_safety(opts :: Keyword.t()) :: mode()
  @callback replay_capabilities(opts :: Keyword.t()) :: capabilities()
end
