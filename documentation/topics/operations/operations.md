<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Operations

Operate the PostgreSQL claim store after installation. This guide covers planned
cleanup, partition health, and checkout capacity for concurrent protected actions.

## Installation

Use the [first-action tutorial](../../tutorials/get-started-with-ash-onetime.md) with Igniter.
To generate the migration without Igniter, run the task below and apply it with your usual
Ecto migration runner.

```sh
mix ash_onetime.gen.migrations --repo MyApp.Repo
mix ecto.migrate
```

Use `--claims hash --claim-partitions COUNT` to opt into hash-partitioned claim tables.
Use `--fact-tables name1,name2` to generate [context boundary](../admission/context-boundary.md)
fact tables. For an existing installation, follow the [upgrade guide](upgrading.md).

The migration creates authoritative idempotency claims, nonce claims, response payload
partitions, collision constraints, cleanup functions, and deletion guards. Claim parents may
be unpartitioned or hash-partitioned by `operation_hash`; response payloads use date
partitions plus a default partition. All identifiers are quoted and every operation keeps the
operation hash in its logical key.

## Claim cleanup

Run bounded cleanup manually or with the optional Oban worker:

```sh
mix ash_onetime.prune --repo MyApp.Repo --batch-size 500
```

Cleanup deletes only unheld claims strictly past their replay/retention horizon, keeps processing
external recovery points, removes response bytes atomically with completed claims, and drops
only empty expired payload partitions after obtaining the required lock. Batch size and
prefix are explicit. Schedule `AshOnetime.Oban.CleanupWorker` only if Oban is installed.

## Operation holds

A completed idempotency claim with `hold_reference` is retained regardless of `retain_until`.
The caller must release it in the operation's settling transaction. If it never releases, the
record and its payload are kept forever by design.

External completion restarts retention from its statement time using the configured
elapsed seconds. Hold release restarts the same elapsed window and preserves any later
existing deadline. Both are independent of the connection's `TimeZone`, including daylight
saving transitions; a configured day of 86,400 seconds remains 86,400 elapsed seconds.

Monitor held operations:

```elixir
AshOnetime.Store.held_backlog(target)

# {:ok, %{held_count: count, oldest_age_seconds: seconds_or_nil}}
```

The age is measured from the oldest held claim's admission. With no held claims it is `nil`.
`mix ash_onetime.doctor --repo MyApp.Repo --live` prints the same figures and verifies the
operation-hold column, validated CHECK, partial indexes, guard/cleanup definitions and ALWAYS
firing modes on package triggers, including fact tables and partitions. Run it once for each
runtime role using that role's database connection; it refuses owner-equivalent runtime roles
and names them. It also names every event trigger with an untrusted function owner or holder,
even when disabled. With
row security applying to its current role (row security enabled and FORCE or a non-owner,
without superuser/BYPASSRLS), it explicitly labels them **rows visible to this role, not an
installation total**. The Store read likewise observes only visible rows. Use a maintenance
role with the appropriate policy when an installation-wide view is needed.

Cleanup skips held claims. Reap selects only processing rows. During partition roll, the
`DEFAULT` drain moves the month's response payloads into the new partition, including
held responses. Each held claim keeps its hold and its stored response.

The BEFORE DELETE guard stops ordinary DELETEs even by an owner or superuser with SQLSTATE `23514`.
Claims and nonce DELETE guards fire ALWAYS. In replica mode a writer able to SET to the
relation owner may delete at once, leaving payload deletion to logical apply; all other
writers still face the origin rules. Fact append-only triggers always refuse mutations.
TRUNCATE, DROP and disabled triggers remain outside these guards.
The payload prune retains an occupied month even when its held claim's deadline is long past.

Existing installations need the [operation-hold upgrade](upgrading.md#database-migrations).
References are unique within the installation's logical partition; release clears every visible
claim sharing the reference, so use a UUID per operation. See
[Idempotency](../strategies/idempotency.md#keep-an-open-operation-s-record) for the transaction and Ash change
APIs and the settle-before-commit race.

## Abandoned claims

The reaper preserves unresolved external claims. See [Maintenance](maintenance.md)
for eligibility and the retained recovery backlog.

`AshOnetime.Store.reap(target, batch_size, abandonment_seconds)` deletes only abandoned
`local` processing claims. Each must be older than the abandonment horizon and the hard
one-day floor, past its retention deadline and unheld. The DELETE guard enforces the same
conditions. Size the horizon above legitimate local transaction lifetimes.

Run the reaper manually or with the optional Oban worker, mirroring cleanup:

```sh
mix ash_onetime.reap --repo MyApp.Repo --abandonment-seconds 1209600
```

`--abandonment-seconds` defaults to 604800 (7 days) and must be at least the 86400-second (1 day)
floor; `--batch-size` defaults to 500. Schedule `AshOnetime.Oban.ReapWorker` only if Oban is
installed, on its own far slower cadence than `AshOnetime.Oban.CleanupWorker`. Before reaping,
observe the backlog with `AshOnetime.Store.processing_backlog(target)`, which returns
`{:ok, %{processing_count: n, oldest_age_seconds: seconds}}`. The age is `nil` when the
backlog is empty. Investigate growth before shrinking the abandonment horizon.

## Forward response partitions

The payload table is range-partitioned by month. Fresh migrations calculate the window
from the transaction's current month. Cleanup deletes expired claims and their payloads;
prune drops only expired, empty named partitions and never drops `_default`.

After the maintenance upgrade, the runtime role calls owner-owned functions through its
declared maintenance role. The roll creates forward months and recovers historical months
whose rows are in `_default`, with at most 24 total months created per call:

```sh
mix ash_onetime.roll_partitions --repo MyApp.Repo --months 6
```

The roll serializes by the payload parent's OID. Recovery moves every payload column without
changing claim locators, attaches the new child, copies policies and flags, and explicitly
restores `_default`'s FORCE flag. Every created child is owner-only, including column grants
and grant options. Runtime queries use the parent. A failed recovery leaves all rows,
partitions, flags, ACLs, and step records unchanged.

There is no separate `ash_onetime.gen.roll_forward` task. A subsequent roll repairs missed
months, including past months. Schedule it ahead of the retention horizon and inspect the
per-schema `ash_onetime_maintenance_status()` facts for coverage and `_default` backlog.

### Worker retries

The three Oban workers use jittered backoff capped at 120 seconds and default to three
attempts. Cleanup discards delay expiry. Partition discards can leave monthly coverage
gaps that route payloads to `_default`.

Query discarded maintenance jobs.

```sql
SELECT queue, attempt, max_attempts, inserted_at, discarded_at
FROM oban_jobs
WHERE state = 'discarded' AND queue IN ('ash_onetime_cleanup', 'ash_onetime_reap', 'ash_onetime_partitions')
  AND discarded_at > now() - interval '24 hours';
```

A discarded `PartitionWorker` can be retried with `mix ash_onetime.roll_partitions`.
For recurring discards, inspect the job errors and lock waits in `pg_stat_activity`.

### Upgrade check

`PartitionWorker` runs on `:ash_onetime_partitions`. When the queue is absent, jobs
stay available without entering the discard count. Check the queue for stalled jobs.

```sql
SELECT queue, count(*) AS stuck, min(inserted_at) AS oldest
FROM oban_jobs
WHERE state = 'available' AND queue = 'ash_onetime_partitions'
  AND inserted_at < now() - interval '1 hour'
GROUP BY queue;
```

If jobs remain available past your roll cadence, check that Oban is running the queue
with positive concurrency, for example `queues: [ash_onetime_partitions: 1]`.

## Runtime settings

A context-multitenant prefix must be 1 to 63 bytes. PostgreSQL truncates identifiers at
63 bytes, so admission refuses an invalid prefix with `:missing_prefix`.

Configure a completed-response cache with `config :ash_onetime, :cache, MyCache` and set
`:cache_timeout` in milliseconds. The default is `AshOnetime.Cache.None`. Implement
`AshOnetime.Cache` to use another backend. See [Idempotency](../strategies/idempotency.md)
for the authoritative cache checks.

See [Phoenix integration](../../how-to/phoenix.md) for header extraction and
[Telemetry](telemetry.md) for the event catalog.

## DPoP replay fence operational characteristics

A `:one_time_nonce` protection with `commit: :independent` needs a second connection from
the same pool while the Ash action holds its connection. Size pool capacity for the action
and its concurrent claims. A checkout failure refuses admission with `:checkout_unavailable`.

The committed-claim worker's deadline is 30 seconds. Expiration emits
`[:ash_onetime, :store_uncertainty]` with `result_class: :worker_timeout`. Disconnects
and other unknown dispatches have separate classes and also fail closed. Use the
[connection pool runbook](../../how-to/operational-runbooks.md#pool-saturation) to investigate.

## Operational guides

- [Maintenance](maintenance.md) explains eligibility and the durable recovery boundary.
- [Row-level security](row-level-security.md) covers role setup, privileged routines, and pruning.
- [Operational runbooks](../../how-to/operational-runbooks.md) cover backlog, discarded jobs,
  checkout saturation, and database restores.
- [Tokens and key custody](../strategies/tokens.md#verification-key-rotation) covers key rotation.
