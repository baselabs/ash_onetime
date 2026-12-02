# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Recovery.Run do
  @moduledoc """
  Runs recovery in the consumer's transactional generic Ash action.

  Declare this implementation with `run {AshOnetime.Recovery.Run, protection: :action_name}`
  and name the generic action in the protected action's `recovery` declaration.
  """
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context), do: AshOnetime.Recovery.run(input, opts, context)
end
