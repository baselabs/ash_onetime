# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.RecoveryInput do
  @moduledoc """
  The admitted claim and current attempt passed to `c:AshOnetime.ExternalEffect.recover/3`.

  See [External effects and recovery](../../documentation/topics/admission/external-effects.md).

  `binding` is the decoded value captured at admission. An original-key retry for a claim
  admitted before recovery bindings were introduced has a nil binding. `subject` is the
  current Ash action input or changeset on an original-key retry or an ambiguous execute.
  Recovery by claim id has no original subject.
  """

  @enforce_keys [:claim_id, :attempt, :admitted_at, :binding, :resource, :action, :subject]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          claim_id: Ecto.UUID.t(),
          attempt: pos_integer(),
          admitted_at: DateTime.t(),
          binding: AshOnetime.RecoveryContext.value(),
          resource: Ash.Resource.t(),
          action: atom(),
          subject: Ash.Changeset.t() | Ash.ActionInput.t() | nil
        }
end
