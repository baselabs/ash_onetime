# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.UnnamedRepo do
  @moduledoc false

  use Ecto.Repo, otp_app: :ash_onetime, adapter: Ecto.Adapters.Postgres
end
