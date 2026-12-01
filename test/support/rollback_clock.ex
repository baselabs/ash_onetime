# SPDX-FileCopyrightText: 2026 Russ Palermo
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.RollbackClock do
  @moduledoc false

  alias AshOnetime.Test.Repo

  def now, do: Repo.rollback(:clock_abort)
end
