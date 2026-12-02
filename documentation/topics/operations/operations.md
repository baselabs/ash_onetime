<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Operations

Operate the PostgreSQL claim store after installation. This guide covers planned
cleanup, partition health, and checkout capacity for concurrent protected actions.

## Install and schedule maintenance

Provision the PostgreSQL roles before migrating. Have each deployment supply the
role names to its migrator and runtime nodes. For example, render these environment
settings per installation and load them in `config/runtime.exs`.

```elixir
import Config

config :my_app, :maintenance_role, System.fetch_env!("MY_APP_DATABASE_MAINTENANCE_ROLE")
config :my_app, :status_roles, [System.fetch_env!("MY_APP_DATABASE_RUNTIME_ROLE")]
```

Both Igniter and the migration task accept `--role-config OTP_APP:KEY` and
`--status-role-config OTP_APP:KEY`. The generated migration stores each reference as
`{:config, otp_app, key}` and resolves it when it runs. The maintenance setting holds
one role name. The optional status setting holds a list of names for roles that need
to read status, such as application request logins.

```sh
mix ash_onetime.gen.migrations --repo MyApp.Repo --role-config my_app:maintenance_role --status-role-config my_app:status_roles
mix ecto.migrate
```

To opt into hash-partitioned claims, pass `--claims hash --claim-partitions COUNT`.
Use `--fact-tables name1,name2` to generate
[context boundary](../admission/context-boundary.md) fact tables. For existing stores,
follow the [upgrade guide](upgrading.md).

With Igniter available, `--status-role` writes the current application's `:status_roles`
setting and generates a reference to it. For deployment, populate the referenced key
from the installation's runtime configuration before migrating.

Reference the same configuration keys in the install module.

```elixir
defmodule MyApp.Onetime do
  use AshOnetime.Install, otp_app: :my_app

  install do
    repo MyApp.Repo
    prefix "public"
    maintenance_role {:config, :my_app, :maintenance_role}
    status_roles {:config, :my_app, :status_roles}
  end

  maintenance do
    runner :external
  end
end
```

Add `MyApp.Onetime` after `MyApp.Repo` in your supervision tree. Declare
`install MyApp.Onetime` in each protected resource's `onetime` block. Pass
`install: MyApp.Onetime` to `AshOnetime.Transaction.idempotency/2` and
`AshOnetime.Transaction.nonce/2`. A context-multitenant resource uses its tenant's
schema. For multiple schemas, declare `prefixes {Module, :function, []}` in place of
`prefix`, and call `AshOnetime.Install.refresh(MyApp.Onetime)` after adding a schema.

Use one command from a job scheduler, or call `AshOnetime.Maintenance.run(MyApp.Onetime)`
from your release. Connect the scheduled runner with the maintenance role or a login that
inherits it. Request nodes that only read status can connect with a configured status role.

```sh
mix ash_onetime.maintain --install MyApp.Onetime
mix ash_onetime.doctor --live --install MyApp.Onetime
```

For Oban, declare `runner :oban` and start the configured `oban_instance` before the install.
Use `AshOnetime.Oban.config([MyApp.Onetime], oban_config)` on scheduling nodes. Any node
that can lead needs the install's cron entry. A queue-only or web-only node uses
`peer: false`. Check the production configuration with
`AshOnetime.Test.assert_maintenance_configured(MyApp.Onetime, oban_config)`.

| Setting | Default and rule |
|---|---|
| Claim retention | Per protected action or Transaction call. Response retention follows the claim unless the action declares an earlier response expiry. |
| `every` | One hour. Oban requires a cadence representable by a static cron expression. |
| `overdue_after` | Twice `every`. A missed or falling-behind step affects readiness. |
| `refuse_after` | Seven days. Must exceed `overdue_after`. |
| `months_ahead` | Six months, within 1 to 24. Roll fills forward months and recovers rows from `_default`. |
| `minimum_window` | Readiness requires contiguous coverage through one calendar month after the overdue horizon. The setting can raise that floor. |
| `batch_size` | 500 rows per routine, within 1 to 10,000. |
| `partition_limit` | Eight partitions per pass, within 1 to 128. |
| `reap_after` | Seven days, with a one-day minimum. Size it above legitimate local processing. |
| Prune lock budget | 2,000 ms. Set `:partition_prune_lock_timeout_ms` in the package configuration. |
| `run_timeout_ms` | 65,000 ms for the four steps in each schema. Used by scheduled and direct runs. |
| `status_timeout_ms` | 65,000 ms for each schema's status read. Used by refresh and direct reads. |

Both budgets accept values from 5,001 through 2,147,483,647 ms. A caller can override
the corresponding budget for each schema with `timeout:`. PostgreSQL uses the smaller
of the statement cap and the remaining budget minus 5,000 ms.

A pass rolls, cleans up, reaps, and prunes, in that order. Each step has its own
transaction. The report lists counts, refusals, and duration per step and schema.
Permanent prune refusals make the pass return `{:error, report}`. The direct
`AshOnetime.Store.cleanup/3` call instead returns `:prune_blocked` in its Store result
and withholds the combined counts and cleanup telemetry in that case.
`:prefixes` and `:steps` select subsets for operator runs. Check readiness with
`AshOnetime.Maintenance.status/1` or `AshOnetime.Maintenance.ready?/1`.

Status uses the database's last success or installation time. Admission refuses after
`refuse_after` or when coverage falls below one calendar month ahead. A failed read keeps the
last verified status for that schema through its earliest deadline. Other schemas
continue to refresh. An unregistered schema returns `:maintenance_undeclared`.
A registered schema without a current verdict returns `:maintenance_unverified`.

### Retention observation

Each schema's status facts include `nonce_cleanup_bound`, the latest cutoff nonce
cleanup has used, and `cleanup_backlog` for `idempotency` and `nonce`,
and `default_rows` for the payload DEFAULT partition. Each count is exact through
10,000 rows and sets `capped` when the actual count exceeds that limit. Each store
has an exact `oldest_age_seconds` or `nil` when it has no eligible rows. Eligibility
uses the same strict retention cutoff as cleanup and excludes held idempotency claims.

`coverage_until` is the exclusive end of the contiguous coverage on the UTC write
calendar. `partition_horizon_days` measures the remaining coverage from
`database_date`. A gap in the current month reports zero days.

The install process emits the following gauge measurements after each refresh.
Both events include `:install` and `:prefix` metadata. The store event also
includes `:store`, either `:idempotency` or `:nonce`.

| Gauge | Event suffix after `[:ash_onetime, :maintenance, :retention]` | Measurement |
|---|---|---|
| `ash_onetime_retention_observation_available` | Same event | `:available` |
| `ash_onetime_payload_partition_horizon_days` | Same event | `:partition_horizon_days` |
| `ash_onetime_payload_default_rows` | Same event | `:default_rows` |
| `ash_onetime_payload_default_rows_capped` | Same event | `:default_rows_capped` |
| `ash_onetime_cleanup_eligible` | `[:store]` | `:eligible` |
| `ash_onetime_cleanup_eligible_capped` | `[:store]` | `:eligible_capped` |
| `ash_onetime_cleanup_oldest_overdue_seconds` | `[:store]` | `:oldest_overdue_seconds` |

An unavailable observation emits only `:available` with value 0. This includes
failed reads and failed contract checks. A failed refresh reports 0 for each
declared or previously observed prefix. When neither is available, one event
reports 0 for the installation with `:prefix` set to `nil`. A verified empty
store reports age 0 in its gauge. Capped flags emit 1 when true and 0 when false.

## Advisory lock keys

Maintenance reserves the two-integer keys below. The first integer is the step
class. The second is the OID of the schema's `ash_onetime_response_payloads`
parent cast to `integer`, preserving all 32 bits.

| Step | Class |
|---|---:|
| Roll | `1095717452` (`0x414F524C`) |
| Cleanup | `1095713612` (`0x414F434C`) |
| Reap | `1095717441` (`0x414F5241`) |
| Prune | `1095716946` (`0x414F5052`) |

`AshOnetime.Maintenance.run/2` tries the key before running the step in the
same transaction. If another transaction holds it, that step reports `:skipped`
with empty counts and refusals. The pass continues and a skip leaves the
step's last-success time alone. Status uses the recorded success to judge
readiness.

The roll and prune SQL routines also acquire their respective keys for direct
calls. Roll waits for its key within the statement deadline. Prune tries its
key without waiting. An orchestrated call already owns the routine's key in
its transaction.

Nonce admission and nonce cleanup share the class `1095716418` (`0x414F4E42`). The
second integer is the OID of the schema's `ash_onetime_nonce_cleanup_bound` relation
cast to `integer`. Admission holds the key shared until its transaction ends. Cleanup,
`ash_onetime_raise_nonce_cleanup_bound(timestamptz)`, and a trusted replica delete hold it
exclusively until they commit. The bound refuses any update from a transaction that does
not hold the key exclusively. The cleanup step cleans nonces first, so it takes the key
before it locks any claim row. A cleanup waiting for the key holds back new nonce
admissions in that schema until it gets the key or its five-second lock timeout expires.
Keep transactions that admit nonces short.

For each tenant and tag, context-boundary appends first take the two-integer
key `(hashtext(tenant), hashtext(tag))`, then take a `bigint` key. Its high 32 bits
hold the tenant hash and its low 32 bits hold the tag hash. This order lets
writers share the pair during a [rolling upgrade](upgrading.md#deployment-order).

PostgreSQL separates the two key spaces and releases the locks at transaction end.
Keep host advisory locks outside the package's keys.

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

## Claim cleanup and forward response partitions

The [maintenance guide](maintenance.md) describes the eligible claims for each step.
Use the install's `reap_after` to set the local abandonment horizon above legitimate
processing times. Observe backlog with `AshOnetime.Store.processing_backlog(target)`.
It reports `processing_count` and `oldest_age_seconds`, with a nil age when empty.

The payload table is range-partitioned by month. Roll creates forward months and
recovers rows from `_default`, up to 24 months per call. It preserves claim locators,
copies parent policies and flags, and restores the FORCE flag on `_default`. New
children carry only owner privileges, including their column ACLs.

A roll that needs a new partition, including a month found in DEFAULT, samples parent and
DEFAULT locks over 2,500 ms when holders are present. It returns `:lock_unavailable` if
a transaction persists across both samples. A fully covered roll with an empty DEFAULT
does not need the parent's exclusive lock. See [Pruning with a busy parent](row-level-security.md#pruning-with-a-busy-parent)
for the prune budget and [Partition maintenance lock contention](../../how-to/operational-runbooks.md#partition-maintenance-lock-contention)
for troubleshooting.

Nonce cleanup moves the schema's nonce cleanup bound to its cutoff before deleting; see
[One-time nonces](../strategies/one-time-nonces.md#cleanup-cannot-reopen-a-spent-proof).
When another component removed nonce claims under a cutoff of its own, pass that cutoff
to `ash_onetime_raise_nonce_cleanup_bound(timestamptz)` as the installation owner or
maintenance role. The routine moves the bound only forward, refuses `NULL` and infinite
values, and returns the bound. It lives in the routine schema once maintenance is
installed, and in the install schema before that.

Inspect coverage and the `_default` backlog with the live doctor. For scheduling and
pool failures, use the [operational runbooks](../../how-to/operational-runbooks.md).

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
- [ADR 0016](https://github.com/baselabs/ash_onetime/blob/54e961e0be357390692f8f991c0af99b1c2150ec/docs/adr/0016-install-declaration-and-enforced-maintenance.md)
  records the installation and admission decision.
- [Row-level security](row-level-security.md) covers role setup, privileged routines, and pruning.
- [Operational runbooks](../../how-to/operational-runbooks.md) cover backlog, discarded jobs,
  checkout saturation, and database restores.
- [Tokens and key custody](../strategies/tokens.md#verification-key-rotation) covers key rotation.
