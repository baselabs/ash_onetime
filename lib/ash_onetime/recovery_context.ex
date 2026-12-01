# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.RecoveryContext do
  @moduledoc """
  Captures the ownership and facts needed to recover a protected external effect by claim id.

  See [Recovery by claim ID](../../documentation/topics/admission/external-effects.md#recovery-by-claim-id).

  Capture a stable description of the admitted effect and its owner. Use string-keyed maps,
  lists, binaries, integers, booleans and nil within the limits of Canonical format 1.
  Store only the facts required for recovery. Keep credentials and other secrets out of the
  binding. Change the version when the meaning of the captured data changes. Recovery refuses
  a claim whose recorded version the current module cannot interpret.

  Authorize the stored binding against the current actor and tenant. This check runs after
  the recovery action's Ash policies and before the library exposes the claim or grants an
  attempt. Finalize a proven peer result through the same authorized local Ash action used by
  normal execution. Return `:hold` when local completion cannot be established.
  """

  @type subject :: Ash.Changeset.t() | Ash.ActionInput.t()
  @type value ::
          nil
          | boolean()
          | integer()
          | binary()
          | [value()]
          | %{optional(String.t()) => value()}
  @type context :: %{
          actor: term(),
          tenant: term(),
          resource: Ash.Resource.t(),
          action: atom()
        }

  @callback version() :: pos_integer()
  @callback capture(subject(), context()) :: {:ok, value()} | {:error, term()}
  @callback authorize(value(), context()) :: :ok | :forbidden
  @callback finalize(term(), AshOnetime.RecoveryInput.t(), context()) :: {:ok, term()} | :hold
end
