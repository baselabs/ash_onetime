# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.CompileFixtures.TicketReactor do
  use Reactor, extensions: [Ash.Reactor]

  action :mark, AshOnetime.CompileFixtures.ReactorTicket, :mark
end
