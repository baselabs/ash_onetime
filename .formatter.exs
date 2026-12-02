# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

spark_locals_without_parens = [
  action: 1,
  batch_size: 1,
  classify: 1,
  codec_opts: 1,
  commit: 1,
  context: 1,
  every: 1,
  executing_only: 1,
  external_effect: 1,
  external_lock_timeout_ms: 1,
  fact_table: 1,
  fields: 1,
  fingerprint: 1,
  hold: 1,
  key: 1,
  limits: 1,
  maintenance_role: 1,
  minimum_window: 1,
  months_ahead: 1,
  oban_instance: 1,
  on_definite_store_failure: 1,
  overdue_after: 1,
  partition_limit: 1,
  pending: 1,
  prefix: 1,
  prefixes: 1,
  produce: 1,
  protect: 1,
  protect: 2,
  reap_after: 1,
  recovery: 0,
  recovery: 1,
  refuse_after: 1,
  repo: 1,
  response: 1,
  response: 2,
  response_retention: 1,
  retention: 1,
  run_timeout_ms: 1,
  runner: 1,
  scope: 1,
  status_roles: 1,
  status_timeout_ms: 1,
  strategy: 1,
  window: 1
]

[
  import_deps: [:ash, :ash_postgres, :spark],
  inputs: ["{mix,.check,.formatter}.exs", "{config,lib,scripts,test}/**/*.{ex,exs}"],
  export: [locals_without_parens: spark_locals_without_parens],
  locals_without_parens: spark_locals_without_parens,
  plugins: [Spark.Formatter]
]
