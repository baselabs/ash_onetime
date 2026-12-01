# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Signer do
  @moduledoc """
  Behavior contract implemented by bounded token signers.

  See [Tokens and key custody](../../documentation/topics/strategies/tokens.md).
  """

  alias AshOnetime.Error

  @type algorithm :: :hmac_sha256 | :ed25519
  @type result(value) :: {:ok, value} | {:error, Error.t()}

  @callback algorithm() :: algorithm()
  @callback sign(binary(), term()) :: result(binary())
  @callback verify(binary(), binary(), term()) :: :ok | {:error, Error.t()}
end
