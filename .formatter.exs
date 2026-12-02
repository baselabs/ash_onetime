# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

[
  import_deps: [:ash, :ash_postgres, :spark],
  inputs: ["{mix,.check,.formatter}.exs", "{config,lib,scripts,test}/**/*.{ex,exs}"],
  plugins: [Spark.Formatter]
]
