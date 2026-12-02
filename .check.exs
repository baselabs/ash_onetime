# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

# CI runs the exit-boundary cases in its dedicated comparator lanes.
test_command =
  if System.get_env("GITHUB_ACTIONS") == "true",
    do: "mix test --exclude exit_boundary",
    else: "mix test"

# The checks that need a build. The edit checks (formatting, unused lock entries, Credo,
# Sobelow, dependency audits and REUSE) need none: CI runs them once, in the gate job, from
# .github/actions/edit-checks and the lock and security steps, so ex_check's curated
# versions of them are off here.
[
  retry: false,
  tools: [
    {:formatter, false},
    {:unused_deps, false},
    {:credo, false},
    {:sobelow, false},
    {:hex_audit, false},
    {:mix_audit, false},
    {:compiler, env: %{"MIX_ENV" => "dev"}},
    {:test_compiler, command: "mix compile --warnings-as-errors", env: %{"MIX_ENV" => "test"}},
    {:ex_unit,
     command: test_command, env: %{"MIX_ENV" => "test"}, deps: [{:test_compiler, exit_status: 0}]},
    {:check_cheat_sheets,
     command:
       "mix spark.cheat_sheets --check --extensions AshOnetime.Resource,AshOnetime.Install.Dsl"},
    {:ex_doc, command: "mix docs --warnings-as-errors", env: %{"MIX_ENV" => "dev"}},
    {:dialyzer, env: %{"MIX_ENV" => "dev"}},
    {:test_dialyzer,
     command: "mix dialyzer",
     env: %{"MIX_ENV" => "test"},
     deps: [:dialyzer, {:test_compiler, exit_status: 0}]}
  ]
]
