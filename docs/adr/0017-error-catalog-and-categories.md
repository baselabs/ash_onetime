<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0017: Error catalog and categories

## Decision

AshOnetime error codes are stable package API. Callers use them to decide what to
report and whether to retry. Republishing an existing outcome under a different
code, including splitting one code into several, requires a major release.

`AshOnetime.Error.Catalog` is the closed mapping from package codes to categories
and HTTP statuses. `AshOnetime.Error.code/1` reads the code from a leaf or an Ash
wrapper. `category/1` and `http_status/1` accept the error or the code and return
`nil` for unknown values. Splode classes control how Ash wraps the error.

## Categories and HTTP

The category describes the outcome. The specific code and operation govern retry.
Statuses are assigned per code so callers can render a consistent response.

| Category | Meaning | Example status |
|---|---|---|
| `:invalid` | Request inputs or options are malformed. | 422 for `:invalid_key` |
| `:rejected` | Verification, an acceptance window, or application policy refused the operation. | 401 for `:verification_failed` |
| `:conflict` | The request conflicts with stored or in-flight state. | 409 for `:request_in_progress` |
| `:unavailable` | A dependency or authoritative outcome is currently unavailable. | 503 for `:lock_unavailable` |
| `:timeout` | A bounded operation expired. | 503 for `:maintenance_timeout` |
| `:failure` | An invariant, trust, integrity, or contract check failed. | 500 for `:store_invariant` |

`:lock_unavailable` identifies a maintenance lock held by another session. Its
category is `:unavailable`, with HTTP 503. `:lock_timeout` describes an expired
lock wait and belongs to `:timeout`, also with HTTP 503.

`Error.new/3` checks the catalog. A strict build raises for an unknown code.
The default build emits `:store_invariant` with fixed text and empty details.
The catalog test accounts for literal constructors, dynamic constructor sources,
Store reasons, and every documented category and status.

## Implementation

- [Error API](../../lib/ash_onetime/error.ex) and [catalog](../../lib/ash_onetime/error/catalog.ex)
- [Catalog completeness test](../../test/ash_onetime/error_catalog_test.exs)
- [Error codes and HTTP status](../../documentation/reference/errors.md)
