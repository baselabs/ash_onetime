# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Recovery.Result do
  @moduledoc """
  A claim's derived state and attempt. A recovery that completes or replays a claim
  returns its stored response projection. A state read omits the response.

  See [Recovery by claim ID](../../../documentation/topics/admission/external-effects.md#recovery-by-claim-id).
  """
  @enforce_keys [:claim_id, :state, :attempt]
  defstruct [:claim_id, :state, :attempt, :response]

  @type t :: %__MODULE__{
          claim_id: Ecto.UUID.t(),
          state: :unresolved | :held | :absent_proven | :finalized,
          attempt: pos_integer(),
          response: term()
        }
end
