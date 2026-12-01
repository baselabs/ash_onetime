# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.CompileFixtures.ReactorDomain do
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

defmodule AshOnetime.CompileFixtures.ReactorTicket do
  use Ash.Resource,
    domain: AshOnetime.CompileFixtures.ReactorDomain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOnetime.Resource]

  alias AshOnetime.CompileFixtures.TicketReactor

  postgres do
    table "reactor_tickets"
    repo AshOnetime.Test.Repo
  end

  attributes do
    uuid_primary_key :id
  end

  actions do
    action :mark, :atom do
      run AshOnetime.CompileFixture.Run
    end

    action :redeem_inferred, :atom do
      transaction? true
      argument :proof, :string
      run TicketReactor
    end

    action :redeem_explicit, :atom do
      transaction? true
      argument :proof, :string
      run reactor(TicketReactor)
    end
  end

  onetime do
    protect :redeem_inferred do
      strategy :one_time_nonce
      scope([{:static, "tickets"}])
      key({:verified, :proof, AshOnetime.CompileFixture.Verifier})
      window(max_age: 60, clock_skew: 5)
    end

    protect :redeem_explicit do
      strategy :one_time_nonce
      scope([{:static, "tickets"}])
      key({:verified, :proof, AshOnetime.CompileFixture.Verifier})
      window(max_age: 60, clock_skew: 5)
    end
  end
end
