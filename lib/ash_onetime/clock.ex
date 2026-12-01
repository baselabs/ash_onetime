# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Clock do
  @moduledoc """
  Trusted clock boundary used when minting and verifying tokens.

  See [One-time nonces](../../documentation/topics/strategies/one-time-nonces.md).
  """

  @callback now() :: DateTime.t()

  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now()
end
