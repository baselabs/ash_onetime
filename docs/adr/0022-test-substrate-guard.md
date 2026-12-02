<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# ADR 0022: PostgreSQL test substrate guard

This record explains the checks that protect contributors and shared
PostgreSQL installations when the suite exercises real database behavior.

## Decision

Use a dedicated PostgreSQL server for tests. Before starting the test fixture
application, `test/test_helper.exs` requires `DATABASE_URL` to select
`ash_onetime_test` as `postgres` on IPv4 loopback at an explicit non-default
port. Before migrating, `AshOnetime.Test.Migration.assert_isolated_database!/0`
checks the connected database, server port, and declared PostgreSQL major.

Maintenance and external-state fixtures additionally call
`AshOnetime.Test.ClusterIsolation.assert_per_run_server!/0` before their
cluster-wide work. It compares `ASH_ONETIME_TEST_SERVER` with the hostname
read from the connected server. In GitHub Actions the required hostname
prefix includes the run and attempt. Missing or mismatched identity refuses
fixture setup.

## Context and consequences

An Ecto sandbox and a dedicated database name isolate ordinary fixture
writes. Role and parameter grants can affect other databases on that server.
The URL shape check alone cannot establish that the server is disposable.
The extra guard checks a server-side property, so a loopback port or CI flag
alone is insufficient.

Replication tests use a separate disposable engine in CI. Their fixture
checks the `ASH_ONETIME_LOGICAL_URL` target shape and requires
`wal_level=logical` before creating roles and databases. The per-run hostname
check belongs to the maintenance and external-state fixtures above.
Contributors must use dedicated engines for both paths. [Test setup](../../CONTRIBUTING.md)

## What would change it

A replacement test environment must prove the identity and disposability of
the actual server before cluster-wide changes. It must also exercise real
PostgreSQL transactions, locks, roles, and policies on the declared engines.

## Implementation

- URL check, fixture startup, and connected-server assertion. [Test bootstrap](../../test/test_helper.exs), [migration support](../../test/support/migration.ex), [package boundary tests](../../test/package_boundary_test.exs)
- Per-run guard and its refusal tests. [Cluster isolation](../../test/support/cluster_isolation.ex), [external-state fixture](../../test/support/external_state_case.ex), [maintenance tests](../../test/ash_onetime/store/maintenance_test.exs)
- `LogicalReplicationCase.logical_url!/0` and the logical fixture setup. [Replication fixture](../../test/support/logical_replication_case.ex)
