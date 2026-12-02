<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Upgrades

Update an existing AshOnetime installation for durable external recovery and separate
response expiry. Follow the database migration order and update each external adapter
before starting request nodes on the new dependency.

This guide targets v2.0.0.

This development version is unpublished, and [HexDocs](https://hexdocs.pm/ash_onetime/) covers the published release.

## Dependencies

Set the AshOnetime requirement and update any direct constraints below the
[security floors](../security/compatibility-and-security-floors.md).

```elixir
{:ash_onetime, "~> 2.0.0"}
```

Resolve the affected dependencies, then audit with `mix hex.audit` and `mix deps.audit`.
Apply AshPostgres helper migrations if your Ash or AshPostgres upgrade generates them.
Check the [changelog](../../../CHANGELOG.md) for changes between releases.

## Database migrations

Apply the operation-hold and external-state migrations in that order. Apply the
maintenance migration after both. Fresh installs already include the mandatory state.

```sh
mix ash_onetime.gen.migrations --repo MyApp.Repo --operation-hold
mix ash_onetime.gen.migrations --repo MyApp.Repo --maintenance --role-config my_app:maintenance_role
mix ecto.migrate
```

The first command writes the two mandatory files in timestamp order. To generate all
three in one invocation, combine `--operation-hold --maintenance
--role-config my_app:maintenance_role`. Use `--prefix`
for a named schema and `--tenants` for a tenant migration directory, then apply the chain
for each installed schema. The [maintenance guide](maintenance.md) describes eligibility.

Run as the installation owner. The maintenance migrator needs `CREATE` on the database,
ownership of every routine it replaces, and permission to `SET ROLE` to the payload owner.
That owner needs `CREATE` on the install schema. Scope non-package policies to runtime
roles before applying the maintenance migration. See [Row-level security](row-level-security.md).

### Existing installations before 1.9.2

For a rolling deployment, update request nodes to 1.9.2 first. For an offline cutover,
stop every request node before applying the mandatory migrations. Apply missing historical
prerequisites before the new chain:

1. For an original 0.1 install without the forward-partition index, generate and apply
   `ash_onetime.gen.roll_forward` on a 1.x release that provides it. Preserve its migration.
2. For an install without the logical-partition columns, generate and apply
   `mix ash_onetime.gen.logical_partitions --repo MyApp.Repo`. This backfills the
   `global` partition and widens the key. The down migration refuses non-global rows.

### Deployment order

1. Stop old maintenance jobs, workers, and tasks. Wait for their in-flight
   transactions to commit or roll back before starting the migration.
2. Apply the migration chain. Use one migrator per installation. The operation-hold
   migration builds indexes concurrently and resumes failed builds. A busy external-state
   or maintenance upgrade can return PostgreSQL `55P03` after its five-second lock wait.
3. If the database has context-boundary writers, pause appends and wait for all
   transactions using the old writer code to commit or roll back. Cover Ash actions,
   background jobs, and direct `AshOnetime.Boundary.append_if/5` calls. The old
   two-integer keys and the new bigint keys do not conflict. A mixed deployment
   can keep serving unrelated traffic during the cutover.
4. Roll request nodes from 1.9.2 or start the stopped application on the new release.
   The new code refuses schemas missing mandatory state with `:install_mismatch`.
   Resume boundary writes only on upgraded nodes. Keep appends disabled on each
   old node until it is upgraded or removed.
5. Configure the same role references in the migration and install declaration. The
   migration reads application configuration when it runs. Pass `--role-config OTP_APP:KEY`
   for the maintenance role and `--status-role-config OTP_APP:KEY` for any read-only
   status roles. Supply a role name and a list of role names, respectively.
6. Supervise the install and replace the old workers and Mix tasks with the declared
   runner. See [Install and schedule maintenance](operations.md#install-and-schedule-maintenance).
   Run `mix ash_onetime.doctor --live --install MyApp.Onetime` to verify readiness;
   use the Repo check as each runtime role to confirm trigger modes.

Keep `:maintenance_statement_timeout_ms` at its existing per-statement server cap.
Use `run_timeout_ms` and `status_timeout_ms` in the install declaration to set the
per-schema budgets. The minimum finite Repo and Store query timeout is 5,001 ms.
See [Row-level security](row-level-security.md) for the deadline contract.

After applying the maintenance migration, check the maintenance report for
`:lock_unavailable`. Roll uses that reason for a persistent payload lock holder,
and prune records it as a transient refusal. Use the
[lock contention runbook](../../how-to/operational-runbooks.md#partition-maintenance-lock-contention)
when coverage or reclamation falls behind.

The maintenance conversion can take exclusive locks while validating constraints and
rebuilding historical primary keys. Size the migration window for the claim and payload
tables. See [Operational runbooks](../../how-to/operational-runbooks.md#trigger-modes-during-restore)
for trigger checks after a restore.

## External adapters

Update every `recover/3` adapter to accept `%AshOnetime.RecoveryInput{}` as its
second argument. On an original-key retry or an ambiguous execute, `input.subject` holds
the current changeset or action input. On claim-ID recovery it is `nil`. Use the stored
binding and trusted recovery context on that path. The signature of `execute/3` stays the
same. See [External effects and recovery](../admission/external-effects.md).

Existing processing claims become `:unknown` at attempt 0 and are preserved by maintenance.
Migration leaves their ownership and response bindings null. Claim-ID lookup returns
`:claim_not_found` and pending pages omit them. They still recover through an
original-key retry with `input.binding == nil`. Keep their original peer operation keys.

## Response retention

Existing responses start with the same deadline as their claims. Declare a shorter
`response_retention` on an idempotency protection when clients should stop receiving the
original response before the key stops preventing re-execution. See
[Idempotency](../strategies/idempotency.md#retain-the-claim-after-its-response).

## Rollback

Before stopping request nodes, reconcile every unresolved external claim against the
authoritative peer. A terminal denial can be a stored result when the adapter proves
the terminal decision and the action classifies it for storage. Proven absence alone
keeps the claim open.

Stop request traffic and maintenance before reversing maintenance, external state,
and operation holds in that order. Each down migration refuses unresolved peer claims.
The external-state rollback also refuses expired responses that the old schema cannot
represent. The operation-hold rollback refuses outstanding holds.

For context-boundary writers, wait for all new writer transactions to commit or
roll back before routing appends back to the old release.

Keep the owner-only `ash_onetime_external_state_restore` journal intact. It holds the
routine definitions and execution grants needed to restore the prior schema. The
downgrade migrator must be able to `SET ROLE` to each original owner and grantor.
A failed permission or integrity check rolls the step back.

## Older application code

- Replace verifier and minter struct literals with `AshOnetime.Verified.new/1`.
- Rename protected inputs with reserved verification names. See the
  [Resource DSL](../../reference/resource-dsl.md).
- Move response size limits onto the protection's `limits` declaration.
- When tests supply an explicit verification clock, set
  `config :ash_onetime, allow_clock_override: true` before compiling the dependency.
- Pass `custody_context: context` to `AshOnetime.Token.sign/3`, matching the
  verification option.
