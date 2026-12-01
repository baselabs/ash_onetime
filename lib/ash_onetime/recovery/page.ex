# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Recovery.Page do
  @moduledoc """
  A bounded page of authorized claim ids. Pass `next` as the next call's `after` cursor.
  Nil marks the end of the current listing.

  See [Recovery by claim ID](../../../documentation/topics/admission/external-effects.md#recovery-by-claim-id).
  """
  @enforce_keys [:ids, :next]
  defstruct @enforce_keys

  @type t :: %__MODULE__{ids: [Ecto.UUID.t()], next: String.t() | nil}
end
