<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0016: Install declaration and enforced maintenance

## Decision

A supervised `AshOnetime.Install` declares the Repo, PostgreSQL schemas, database
roles, and recurring maintenance for a store. Protected resources and transaction
admission name that install. PostgreSQL supplies the facts for admission and readiness.
This keeps an omitted migration, stalled schedule, or expired partition window from
silently admitting new claims.

## Registration and readiness

The install owns a registry entry for each schema, keyed by the Repo module, its dynamic
Repo identity, and the schema. A named Repo retains its identity across restarts.
A second live install attempting to register the same schema receives
`:install_mismatch`. Refresh enumerates the schemas again and registers additions.
Call `AshOnetime.Install.refresh/1` after provisioning a schema to verify it immediately.

Readiness evaluates every schema. It reports overdue work, inadequate partition
coverage, backlog, and failed contract checks. The admission gate refuses with
`:maintenance_overdue` at the refusal deadline or below the admission coverage
floor. Missing registration returns `:maintenance_undeclared`. An unavailable Repo
or a schema without a current verified verdict returns `:maintenance_unverified`.

A failed schema read reports that schema as unverified and leaves healthy schemas
eligible for refresh. Admission can use the affected schema's last verified verdict
until its earliest deadline. The install refreshes at the earlier of its next cached
deadline and one quarter of `overdue_after`, capped at five minutes. A live status
read and the install doctor report the current observations.

Status reports bounded retention counts, exact per-store oldest eligible ages, and
contiguous coverage on the UTC write calendar. Refresh emits retention measurements
from the current observation, even when admission still has a cached verdict. A
failed read preserves its database refusal reason alongside `:maintenance_unverified`.

### Status lock probe

The [two-session probe](../../test/ash_onetime/store/maintenance_test.exs) attempts
the same `CREATE TRIGGER` under `ACCESS SHARE` and under the status lock. PostgreSQL
grants trigger DDL's `SHARE ROW EXCLUSIVE` under `ACCESS SHARE`. Partition attachment
and inheritance also use a lock that `ACCESS SHARE` permits.

Status retains recursive `SHARE UPDATE EXCLUSIVE` in the common order and five-second
budget. This is the weakest mode that excludes both classes of DDL while allowing
ordinary reads and writes. The caller's read-only transaction remains usable.
At unsupported isolation, rolling back to the caller's savepoint restores its settings.

## Execution and role configuration

One declared runner invokes the same roll, cleanup, reap, and prune sequence. Each
step has its own transaction. Each schema has its own run budget and status-read
budget, so a slow schema cannot exhaust the next schema's deadline. The install
provides `run_timeout_ms` and `status_timeout_ms`. Direct calls can override them
with `timeout:`.

PostgreSQL caps each maintenance statement at the smaller of the configured
`:maintenance_statement_timeout_ms` and the remaining client budget minus 5,000 ms.
An invalid finite budget is refused before checkout. Regular Store queries also
reserve that margin and preserve a tighter caller statement timeout. This updates
the runtime statement bounds in [ADR 0014](0014-durable-external-claims.md).

Generated migrations can resolve role names from `{:config, otp_app, key}` when they
run. The maintainer can execute the maintenance routines. Declared status roles can
read status. Each schema's verification checks role existence, role membership,
schema usage, and routine execution privileges against PostgreSQL.

## Implementation

- [Install declaration and validation](../../lib/ash_onetime/install.ex) and [registration](../../lib/ash_onetime/install/server.ex)
- [Maintenance orchestration](../../lib/ash_onetime/maintenance.ex) and [deadline calculation](../../lib/ash_onetime/maintenance/deadline.ex)
- [Role resolution and privilege grants](../../priv/templates/migrations/maintenance_helpers.exs)
- [Operations](../../documentation/topics/operations/operations.md) and [schema isolation tests](../../test/ash_onetime/maintenance_isolation_test.exs)
