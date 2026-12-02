# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

lock_dir = Mix.Project.config() |> Keyword.fetch!(:lockfile) |> Path.dirname()

# CI runs the exit-boundary cases in its dedicated comparator lanes.
test_command =
  if System.get_env("GITHUB_ACTIONS") == "true",
    do: "mix test --exclude exit_boundary",
    else: "mix test"

[
  retry: false,
  tools: [
    {:compiler, env: %{"MIX_ENV" => "dev"}},
    {:test_compiler, command: "mix compile --warnings-as-errors", env: %{"MIX_ENV" => "test"}},
    {:ex_unit,
     command: test_command, env: %{"MIX_ENV" => "test"}, deps: [{:test_compiler, exit_status: 0}]},
    {:credo, command: "mix credo --strict"},
    {:check_cheat_sheets,
     command:
       "mix spark.cheat_sheets --check --extensions AshOnetime.Resource,AshOnetime.Install.Dsl"},
    {:hex_audit, command: "mix hex.audit"},
    {:mix_audit, command: ["mix", "deps.audit", "--path", lock_dir]},
    {:ex_doc, command: "mix docs --warnings-as-errors", env: %{"MIX_ENV" => "dev"}},
    {:dialyzer, env: %{"MIX_ENV" => "dev"}},
    {:test_dialyzer,
     command: "mix dialyzer",
     env: %{"MIX_ENV" => "test"},
     deps: [:dialyzer, {:test_compiler, exit_status: 0}]},
    {:sobelow, command: "mix sobelow --exit low --skip --router :none --include-mix-tasks"},
    {:reuse,
     command: [
       "pipx",
       "run",
       "--spec",
       "reuse[charset-normalizer]==6.3.0",
       "reuse",
       "lint",
       "-q"
     ]}
  ]
]
