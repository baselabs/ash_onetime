<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Single-use redemption links

Protect a redemption action so a signed link grants one successful spend. This example
uses the default action-owned nonce transaction. A failed transaction rolls back the spend.

Add the resource to your domain, apply its migration, and supply an application verifier
that checks the signed link and returns trusted facts with `AshOnetime.Verified.new/1`.

```elixir
defmodule MyApp.Redemption do
  use Ash.Resource,
    domain: MyApp.Rewards,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  postgres do
    table "redemptions"
    repo MyApp.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :link_id, :string, allow_nil?: false, public?: true
    attribute :redeemed, :boolean, default: false, public?: true
  end

  actions do
    update :redeem do
      transaction? true
      require_atomic? false
      accept []
      argument :proof, :string, allow_nil?: false
      change set_attribute(:redeemed, true)
    end
  end

  onetime do
    install MyApp.Onetime

    protect :redeem do
      strategy :one_time_nonce
      scope [{:static, "redemption"}]
      # The proof is verified by MyApp.ProofVerifier, which returns trusted AshOnetime.Verified
      # facts. The action argument carries raw token material; it cannot assert verification.
      key {:verified, :proof, MyApp.ProofVerifier}
      window max_age: {10, :minute}, clock_skew: {15, :second}
    end
  end
end
```

Resolve `link` from the authenticated contents of the proof before calling the action.
Authorize that record through the application's normal policies. The verifier receives the
proof plus resource and action, so record and actor binding stays with the application.
See [One-time nonces](../topics/strategies/one-time-nonces.md) for the verifier contract.

With an accepted proof, the first committed redemption spends it. A repeat within the
window returns `:nonce_already_used`.

```elixir
case Ash.update(Ash.Changeset.for_update(link, :redeem, %{proof: proof})) do
  {:ok, redemption} ->
    {:ok, redemption}

  {:error, error} ->
    case AshOnetime.Error.code(error) do
      :nonce_already_used -> {:conflict, "this redemption link has already been used"}
# rule:redemption-recipe-error-fallback
      :request_in_progress -> {:conflict, "a redemption for this proof is already processing"}
      _code -> {:error, error}
    end
end
```

Invalid proofs and store failures take the fallback branch without raising. Pass those
errors through the [shared HTTP helper](phoenix.md#share-one-sanitized-error-mapper) before responding;
keep exception messages inside the application.
