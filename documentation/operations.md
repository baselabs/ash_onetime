<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Operations

This guide covers the install declaration, recurring maintenance, and the operational
checks for an AshOnetime store. Apply the [upgrade sequence](upgrading.md#database-maintenance-upgrade)
before supervising an existing store.

## Install and schedule maintenance

Generate and migrate the store. Set the role references to the OTP application and
configuration keys used by your deployment.

```sh
mix ash_onetime.gen.migrations --repo MyApp.Repo --role-config my_app:maintenance_role --status-role-config my_app:status_roles
mix ecto.migrate
```

Declare the Repo, schema, and the same role references in an install module.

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
from your release.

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
`:prefixes` and `:steps` select subsets for operator runs. Check readiness with
`AshOnetime.Maintenance.status/1` or `AshOnetime.Maintenance.ready?/1`.

Status uses the database's last success or installation time. Admission refuses after
`refuse_after` or when coverage falls below one calendar month ahead. A failed read keeps the
last verified status for that schema through its earliest deadline. Other schemas
continue to refresh. An unregistered schema returns `:maintenance_undeclared`.
A registered schema without a current verdict returns `:maintenance_unverified`.

### Operation holds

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

The age is measured from the oldest held claim's admission; no held claims means `nil`.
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

Cleanup and the DEFAULT drain exclude held rows; reap never selects complete rows. The
BEFORE DELETE guard stops ordinary DELETEs even by an owner or superuser with SQLSTATE `23514`.
Claims and nonce DELETE guards fire ALWAYS. In replica mode a writer able to SET to the
relation owner may delete at once, leaving payload deletion to logical apply; all other
writers still face the origin rules. Fact append-only triggers always refuse mutations.
TRUNCATE, DROP and disabled triggers remain outside these guards.
The payload prune retains an occupied month even when its held claim's deadline is long past.

Existing installations need the [operation-hold upgrade](upgrading.md#v1100--operation-holds-november-13-2026).
References are unique within the installation's logical partition; release clears every visible
claim sharing the reference, so use a UUID per operation. See
[Idempotency](idempotency.md#keep-an-open-operations-record) for the transaction and Ash change
APIs and the settle-before-commit race.

External processing claims retain the peer operation UUID until recovery completes. Their
locality is fixed at insertion: `external` and legacy `unknown` rows are never reapable,
including rows whose latest attempt is unresolved, held or absence-proven. Every maintenance
path preserves these recovery points and their outcome rows. Their storage is intentionally
unbounded; monitor `kept_external` in the reaper's step record and investigate unresolved
operations through authoritative peer recovery.

`AshOnetime.Store.reap(target, batch_size, abandonment_seconds)` deletes only abandoned
`local` processing claims. Each must be older than the abandonment horizon and the hard
one-day floor, past its retention deadline and unheld. The DELETE guard enforces the same
conditions. Size the horizon above legitimate local transaction lifetimes.

Each pass reaps eligible local processing claims. Use the status backlog to detect
growth and set `reap_after` above the longest legitimate local operation. The
[maintenance reference](maintenance.md) lists the eligibility rules.

### Forward response partitions

The payload table uses calendar-month partitions and a default partition. The roll recovers
rows from `_default` and creates forward months, up to 24 months per call. It preserves
claim locators, copies parent policies and flags, and restores the FORCE flag on
`_default`. New children carry only owner privileges, including their column ACLs.

A context-multitenant tenant prefix must be 1..63 bytes — PostgreSQL truncates identifiers at
63 bytes (NAMEDATALEN), so a longer prefix could route two tenants to the same schema. Both
admission and cleanup reject an out-of-range prefix (admission fails closed with
`:missing_prefix`) rather than truncating.

Configure an optional completed-response cache with `config :ash_onetime, :cache, MyCache`
and a bounded `:cache_timeout`. Implement `AshOnetime.Cache`; treat every value as untrusted.
The default `AshOnetime.Cache.None` needs no application configuration or supervision tree.

`AshOnetime.Plug` can copy configured headers into `conn.private.ash_onetime.untrusted`; it
does not verify them. Trusted verification remains inside the protected action.

Telemetry events are `[:ash_onetime, event]`, where event is `:admission`, `:conflict`,
`:replay`, `:fingerprint_mismatch`, `:verification`, `:encoding`, `:cache`, `:cleanup`, `:reap`,
`:external_recovery`, `:store_uncertainty`, or `:untracked_execution`. The `:reap` event carries a
`:claims_reaped` count for each bounded reaper run. Metadata is exactly
`strategy`, `resource`, `action`, and `result_class`; measurements are only `duration` or
`count`. Raw keys, scopes, tokens, fingerprints, payloads, signatures, resolver identities,
exceptions, and store results are never telemetry fields.

### DPoP replay fence operational characteristics

A `:one_time_nonce` protection with `commit: :independent` (the DPoP §11.1 replay fence,
ADR-0003) routes its claim through the
`claim_committed` worker, which spawns a process that opens its own transaction on its own
connection. Two operational characteristics apply, inherited from the external-effect path but
now exercised per-request rather than per-external-effect:

- **Connection-pool pressure.** The worker needs a checkout from the same pool while the
  caller's action transaction still holds one — effectively +1 connection per in-flight protected
  request. Under `pool_size N` concurrent protected actions, the `(N+1)`th blocks waiting for a
  checkout; under sustained burst this surfaces as latency and, at the limit, a
  `:checkout_unavailable` rejection (which fails closed — the request is rejected, never
  admitted unsafely). Size the pool for the expected concurrency of DPoP-protected endpoints.
- **30s worker timeout.** If the worker stalls (slow query, lock contention on the unique index,
  pool pressure), admission blocks for up to 30s before the worker times out and returns
  a `:worker_timeout` result, which surfaces as a `[:ash_onetime, :store_uncertainty]` telemetry
  event with `result_class: :worker_timeout` and a typed store error. This is distinct from a
  genuine disconnect (`result_class: :disconnected`) and from other unknown dispatches
  (`result_class: :unknown`): all three fail closed and none can cause a silent re-admit, but the
  `:worker_timeout` class names the stall condition an operator should triage as pool/lock/contention
  (raise the pool, inspect the slow query) rather than a network partition (the `:disconnected`
  triage). A rising `:worker_timeout` rate is the signal to size the pool for DPoP-protected
  concurrency.

The fence's fail-closed posture means neither characteristic can reopen the replay gap the fence
exists to close — the worst case is rejection under stress, never a double-spend.

## Runbooks

Named procedures for the operational failure modes the library surfaces. Each names the
symptom, the diagnostic query, and the remediation. Every procedure is safe to run against
a live authoritative store unless noted.

### backlog-stuck — abandoned `processing` recovery points accumulating

**Symptom.** Sustained `:outcome_unknown` or `outcome_unrecorded` recovery telemetry,
a growing `processing_count`, or old unresolved external operations in maintenance status.

**Diagnose.** Separate local abandonment from unresolved external work for each installation:

```sql
SELECT effect_local, count(*) AS processing_count,
       extract(epoch from now() - min(inserted_at))::int AS oldest_age_seconds
FROM ":prefix".ash_onetime_idempotency_claims
WHERE state = 'processing'
GROUP BY effect_local;
```

**Remediate.** Recover external operations through the peer using the original claim UUID.
Do not delete an unresolved claim to free its key. An ambiguous result remains retained until
a retry obtains a final peer result and completes the claim. A proven absence permits
another execution under the same key; it does not itself complete or discard the claim.
A definitive business rejection can be a final result after the peer durably accounts for
it: return `{:ok, terminal_result}` from the adapter and store it through the protected
action's codec and classifier. Reconcile every unresolved operation this way before an
ordered rollback, then stop callers and maintenance. If a decision remains ambiguous,
retain its recovery point and postpone removal of its protection. Address sustained
`outcome_unrecorded` by checking worker connections, lock waits and consumer policies.

For local processing backlog, check the install's `reap_after` against its longest
legitimate local operation. Run the install pass and confirm the eligible backlog clears.

### Discarded maintenance jobs

Alert when retries are exhausted on the maintenance queue.

```sql
SELECT queue, attempt, max_attempts, inserted_at, discarded_at, args
FROM oban_jobs
WHERE state = 'discarded' AND queue = 'ash_onetime_maintenance'
  AND discarded_at > now() - interval '24 hours'
ORDER BY discarded_at DESC;
```

Run the live doctor for the install and inspect the failed steps, coverage and
`_default` status. Correct the reported cause, run maintenance, and confirm the
install is ready. Use the Oban boot check to validate the scheduling node's cron
configuration.

### pool-saturated — worker timeouts or checkout failures rising

**Symptom.** `[:ash_onetime, :store_uncertainty]` with `result_class: :worker_timeout`
climbing, or `:checkout_unavailable` (`[:ash_onetime, :untracked_execution]` may follow for
opted-in idempotency). The committed-claim worker needs a +1 connection checkout per
in-flight protected request (ADR-0003); under `pool_size N` concurrent protected actions the
`(N+1)`th blocks, and at the limit the 30s worker timeout fires. All paths fail closed — the
worst case is rejection under stress, never a double-spend — but a rising rate degrades the
DPoP-protected endpoint.

**Diagnose.** Confirm the timeout class is the dominant uncertainty signal (distinct from
`:disconnected`, which is a network partition, and `:unknown`, which is an unspecified
dispatch). In your telemetry backend, filter the `[:ash_onetime, :store_uncertainty]`
stream by `result_class`; to compare the classes live, tally them in IEx attached to the
running release:

```elixir
handler = fn _event, _measurements, %{result_class: result_class}, _config ->
  Agent.update(AshOnetime.UncertaintyTally, fn tally ->
    Map.update(tally, result_class, 1, &(&1 + 1))
  end)
end

{:ok, _} = Agent.start_link(fn -> %{} end, name: AshOnetime.UncertaintyTally)
:ok = :telemetry.attach("ash-onetime-uncertainty-tally", [:ash_onetime, :store_uncertainty], handler, nil)

# under load, then read the distribution and clean up:
Agent.get(AshOnetime.UncertaintyTally, & &1)
:ok = :telemetry.detach("ash-onetime-uncertainty-tally")
Agent.stop(AshOnetime.UncertaintyTally)
```

`result_class` is `:sent`, `:unknown`, `:disconnected`, `:lock_timeout`, or
`:worker_timeout` (see [Telemetry](telemetry.md)); a rising `:worker_timeout` share is
the pool-pressure signal.

Inspect live lock waits and checkout pressure during the worker's window:

```sql
SELECT activity.state, activity.wait_event_type, activity.wait_event,
       count(*)
FROM pg_stat_activity activity
WHERE activity.state != 'idle'
GROUP BY 1, 2, 3
ORDER BY count(*) DESC;
```

Watch checkout queueing on the repo's query event — `:queue_time` is measured on every
pooled checkout (zero when the checkout was instant; it is absent only when the
connection was already held, e.g. inside a transaction). Tally it with `:counters` —
atomic and process-free, so the diagnostic adds no serialization to the query path:

```elixir
counters = :counters.new(2, [:write_concurrency])

handler = fn _event, measurements, _metadata, counters ->
  if queue_time = measurements[:queue_time] do
    ms = System.convert_time_unit(queue_time, :native, :millisecond)
    :counters.add(counters, 1, 1)
    if ms > 50, do: :counters.add(counters, 2, 1)
  end
end

:ok = :telemetry.attach("checkout-queue-watch", [:my_app, :repo, :query], handler, counters)

# exercise the DPoP-protected endpoint, then read {checkouts, waits_over_50ms}:
{:counters.get(counters, 1), :counters.get(counters, 2)}

# when done, detach:
:ok = :telemetry.detach("checkout-queue-watch")
```

Attaching an anonymous handler prints a one-time `local function ... performance
penalty` warning — expected for a diagnostic session. A rising share of waits over
50 ms (tune the threshold to your latency budget) while `:worker_timeout` climbs is
pool pressure: in-flight protected actions are holding connections. Connection counts
cannot establish this — the pool opens all `pool_size` connections eagerly, and
`pg_stat_activity` counts every session on the database (other nodes, tooling,
autovacuum) — the checkout wait can.

The event prefix is your repo module's underscored path: `MyApp.Repo` publishes
`[:my_app, :repo, :query]`, `MyApp.Accounts.Repo` publishes
`[:my_app, :accounts, :repo, :query]`.

**Remediate.** Raise the pool size to accommodate the `(N+1)` checkout pattern for the
expected concurrency of DPoP-protected endpoints:

```elixir
config :my_app, MyApp.Repo, pool_size: 20  # was 10, for example
```

If the timeout class is `:disconnected` instead, triage as a network partition (check
`pg_stat_activity` for connection churn, the load balancer, the Postgres instance health) —
not a pool-sizing issue. If it is `:unknown`, inspect the worker's exit reason in the Oban
job or application logs; that class names an unspecified dispatch failure a pool raise will
not fix.

### Trigger modes during restore

A full `pg_dump` restore preserves ENABLE ALWAYS (`tgenabled = 'A'`) on parents and
partitions. A data-only restore with `--disable-triggers` leaves triggers at ORIGIN (`'O'`):
trust refuses that installation and the live doctor names every affected package trigger,
including fact triggers. Restore the mode on each parent with:

```sql
ALTER TABLE schema_name.table_name ENABLE ALWAYS TRIGGER trigger_name;
```

The supported data-only restore uses a trusted role able to SET to each package relation's
owner, with `PGOPTIONS='-c session_replication_role=replica'`, without `--disable-triggers`.
The claims and nonce guards then admit apply without repeating payload deletion. Fact tables
remain append-only. Run the live doctor once for each runtime role after restore.

### restore-from-backup — a database restore has rewound admission state

**Symptom.** This runbook is preventive: read it BEFORE restoring a backup (PITR or snapshot)
of a database carrying `ash_onetime` authority. PostgreSQL's claim tables ARE the admission
truth, and a restore rewinds them: every claim committed after the restore point is gone, so
the store no longer knows those keys were spent. What that means per strategy:

- **One-time nonces:** a proof whose spend committed after the restore point becomes
  spendable again. The exposure is bounded by the proof's acceptance window
  (`max_age + clock_skew` — typically minutes): once the window closes, the restored-away
  claim could not have admitted anyway. Restores landing well past the window carry no
  nonce exposure.
- **Idempotency:** a key whose effect completed after the restore point executes FRESH on
  retry — the restored store has no claim, and the retry's fingerprint matches (it is the
  same request), so it admits rather than conflicts. The protected effect can fire twice.
  An external retry with a lost claim gets a new claim UUID and peer operation key, then
  executes as fresh. Recovery under that new key cannot discover the prior effect;
  business-level reconciliation must use application logs and peer records.
- **Cross-system disagreement:** external systems (payment providers, webhook targets)
  remember effects the restored store has forgotten. The application's own logs and the
  peers' records for the post-restore-point period are the source of truth for what actually
  happened.

**Diagnose.** Establish the restore point (PITR target or snapshot age), then enumerate what
ran after it — from application logs, the external peers' ledgers, or both. The database
cannot tell you what was lost; the rows are gone. Anything effectful that succeeded after the
restore point is in scope for reconciliation.

**Remediate.**

1. Minimize the window: restore to just before the incident rather than an older snapshot —
   every hour cut from the rewind is an hour of effects that cannot re-execute.
2. Fence the nonce window if it matters: if proofs with acceptance windows spanning the
   restore point are replayable by an adversary (not just a retrying client), block their
   redemption at the edge until the windows close. Minutes of fencing, not hours.
3. Reconcile external effects: for every post-restore-point effect, confirm against the peer
   whether it happened using a business identity that survives the restore. The recover
   protocol helps only while the original claim and its operation key survive. A restored-away
   claim receives a new key on retry, so the library cannot reconcile it automatically.
4. Roll the partition window forward: the restored (older) `ash_onetime_response_payloads`
   partition set may have a lapsed forward window — new payloads would route to `_default`
   and never drop. Run `mix ash_onetime.maintain --install MyApp.Onetime` after the restore
   and re-check the stranded count with the live doctor.
5. No special cleanup action: `prune`/`reap` continue from the restored state under their
   usual guards; retention horizons rewound with everything else.

Restoring per-tenant schemas (`--prefix`) or logical partitions rewinds only that authority's
claims — scope the reconciliation the same way.

## Row-level security

A consumer may put FORCE row-level security on the claims and payload tables, keyed per
tenant on `logical_partition`. Under FORCE RLS any count a non-owner runs can be narrowed
to the current tenant, so a partition holding other tenants' replay payloads could read
as empty. ash_onetime's prune never trusts such a count — and never needs to:

**The prune decides as the table owner, inside a per-partition savepoint.** Only the table
owner can `DROP TABLE` anyway, so the owner uses its own exemption, scoped to a
subtransaction no other session can observe. Per past-retention partition it takes the
DROP's own `ACCESS EXCLUSIVE` lock on the parent first, then the child and the `_default`
partition without waiting, re-verifies by OID that the relation is a plain-heap
child of the schema's payload parent owned by the routine owner, applies an uncommitted
`ALTER TABLE … NO FORCE ROW LEVEL SECURITY`, refuses if FORCE is still on (a DDL hook
can reapply it), and probes emptiness with `EXISTS` while `row_security` is disabled.
`row_security=off` is armed before the ALTER and remains a required fail-closed defense
through the probe. The probe stops at the first live row, so an occupied partition holds
the parent lock only briefly rather than for a full scan.
PostgreSQL exempts the owner of a non-FORCEd table before it consults `row_security`
(`check_enable_rls`), so the probe is unfiltered or errors — whatever policies exist, in
any shape (restrictive direct, `TO PUBLIC`, via group membership; a missing permissive
policy; an attached partition without grants). That is a mechanism, not a list of cases.
Empty ⇒ drop; otherwise — or on any statement error — rollback-to-savepoint restores
FORCE invisibly to every other session and the partition is reported as kept.

**Maintenance privileges.** The unreleased upgrade replaces caller-owned maintenance SQL
with per-schema SECURITY DEFINER functions owned by the payload parent's owner. Runtime
schedules need membership in the declared maintenance role, with no owner login or owner
membership. The runs table and every child are owner-only; runtime DML addresses the parents.
Non-package policies must be scoped to runtime roles. Any additional policy applying to the
owner directly, through PUBLIC, or through role membership refuses cleanup and reap with
`:maintenance_blinded`. Any relation-shape difference or package-routine digest mismatch refuses before work starts
with `:untrusted_dependency`. The check compares stored node trees without deparsing and
runs after recursive SHARE UPDATE EXCLUSIVE locks on every package root. Runtime DML
continues; inheritance, partition, and trigger DDL cannot enter between the check and work.
The install revokes MAINTAIN. Install, each maintenance step and status audit effective
MAINTAIN on every package relation; TRIGGER, TRUNCATE and REFERENCES on the three roots;
and SELECT, INSERT, UPDATE, DELETE, TRIGGER, TRUNCATE, REFERENCES and MAINTAIN on children
and the ledger. Column SELECT, INSERT, UPDATE and REFERENCES count on owner-only relations;
column REFERENCES counts on roots. The audit includes predefined read/write/maintenance
roles, SET and ALTER SYSTEM on `session_replication_role`, membership in
`pg_create_subscription`, and subscriptions in this database owned by untrusted roles.
It refuses every non-predefined holder, even an unreachable NOLOGIN group, because a
holder-owned proxy object can expose its privileges. Predefined roles count through any
membership from a runtime, maintenance, current, session or LOGIN role, including ADMIN-only
membership. Superusers and owner-equivalent roles remain the trusted-server boundary.

The containment audit follows all dependencies, internal parts and extension members to a
fixpoint, including the low-OID `plpgsql` extension and every containing schema (`public`
and `pg_catalog` included). Accepted owners are the package owner, superusers and
`pg_database_owner` with an accepted database owner. Every holder of another accepted owner
must be a superuser or a member of the package owner. Refusals name the object, owner and
holder. Transfer an offending schema or dependency to an accepted owner, or revoke every
untrusted membership path before resuming. `DROP DATABASE` is outside this boundary.
Every database event trigger, including disabled triggers, has its function ownership and
holders checked by trust and the live doctor; transfer an untrusted function to an accepted
owner before maintenance. Extension install and update scripts are server code that the
server administrator installs. Depending on the control file they run as the bootstrap
superuser or as the installing role. Either way they are outside the trust model, like
superusers.

On `:untrusted_dependency`, revoke the forbidden table, column or parameter grant from its
holder, or remove the predefined-role membership path; revoke every path, including ADMIN.
Remove or transfer an untrusted subscription to the trusted owner under the operator's
normal change process; revoking `pg_create_subscription` alone does not remove it. SELECT
remains refused: existing children do not guarantee the root's RLS flags and policies, even
though forward roll copies them to new payload children. Replace broad backup read grants
(such as `pg_read_all_data`) with SELECT on package parents and other required application
relations, without grants on package children or the ledger. Check maintenance status again
before resuming steps. Transient lock refusals remain separate from permanent prune refusals
in the recorded facts. See [Security](security.md#maintenance-and-the-trusted-server).

Package tables stay in the selected table schema. Routines live in the owner-owned schema
`ash_onetime_` plus the first 48 lowercase hexadecimal characters of SHA-256 of the table
schema's UTF-8 name. The install record and status record both schema names, and the Store
resolves the actual table namespace before addressing its routine schema. Installation
revokes PUBLIC CREATE, grants USAGE to the maintenance role, and each step audits effective
CREATE under the trusted-owner/server boundary described in [Security](security.md).
Publish package tables without row filters. A non-NULL publication row filter refuses the
step with `:untrusted_dependency`; publication membership without a filter is supported.

External completion arms the protection's `external_lock_timeout_ms` separately for its
payload INSERT and claims UPDATE, restoring the caller's previous `lock_timeout` after each
successful statement. SQLSTATE `55P03` returns `:request_in_progress` and rolls completion
back while retaining the committed processing claim for recovery.

Store SQL reserves 5,000 ms between the PostgreSQL statement timeout and the
effective Ecto timeout. A finite Repo or query timeout must exceed 5,000 ms. A
caller-owned transaction needs enough time for the Store call to finish. The Store
keeps any tighter PostgreSQL timeout already set by that caller.

Store maintenance calls each run in a transaction with a separate
`SET LOCAL statement_timeout` statement before the function call. Configure
`config :ash_onetime, :maintenance_statement_timeout_ms, 60_000` to cap each server
statement. The valid range is 1 through 2,147,483,647 ms.
Invoke Store maintenance outside a caller-owned transaction. It refuses nested calls with
`:in_transaction` before sending SQL, preserving the caller's settings and pending work.
A direct caller of any definer function must set its own `statement_timeout` before calling
it. An in-function setting cannot arm the current statement's timer. A 57014 cancellation
returns `:maintenance_timeout`, with the fixed message "maintenance statement timed out"
and empty details; retry the rolled-back step. Definers pin `search_path`,
`DateStyle = 'ISO, YMD'`, and `row_security = on`, restoring caller settings on return.

`installed_at` is the install row's creation time inside the migration transaction.
This is conservative: overdue and refusal deadlines start no later than commit.
The reaper accepts 86,400–315,576,000,000 seconds. SQL rejects NULL or an out-of-range
horizon with SQLSTATE `22023`; the Store reports `:invalid_request`.
If an accepted horizon reaches before PostgreSQL's finite timestamp range, no finite
claim is old enough; the reap returns zero rather than raising a timestamp underflow.

Operational notes:

- **One lock budget per prune run.** `config :ash_onetime, :partition_prune_lock_timeout_ms, 2_000`
  (1–5,000 ms; invalid values return `:invalid_request`) bounds the whole call, including lock and trust preflight, not
  each lock: a pending parent `ACCESS EXCLUSIVE` queues every tenant's payload reads and writes,
  so one run can stall that traffic for at most the budget plus the candidate in flight. Each
  parent lock waits only for what remains of the budget; a timeout keeps that candidate with
  reason `:lock_unavailable`, and candidates left when the budget is spent are not examined
  (not counted) until the next run. The child lock is requested while the parent is held, so it
  never waits (`NOWAIT`): a child held by a direct reader or vacuum is kept as
  `:lock_unavailable` and the pass moves on. Taking the parent lock first prevents the late DROP
  upgrade cycle. The caller's `lock_timeout` and `row_security` settings are restored on every
  successful drop or savepoint rollback.
  Dropping a partition also locks the `_default` partition; that lock is taken without waiting
  too, so a `_default`-only holder keeps the candidate as `:lock_unavailable` instead of making
  the drop wait while the parent is held.
- **Running the prune around long transactions.** While something holds the payload table for
  longer than the budget (a backup, a long report, a session idle in a transaction), each cleanup
  run can stall payload traffic once, for up to the budget, and reclaims nothing. Retention is
  unaffected. To avoid the stall: schedule the owner-run prune outside backup and reporting
  windows; or run cleanup with `partition_limit: 0` during them (claim cleanup still runs); or
  lower `:partition_prune_lock_timeout_ms` (a few hundred milliseconds still clears ordinary
  short transactions). Pruning catches up on the first run after the holder ends.
- **One pruner per payload table.** Overlapping cleanups (an Oban run and the mix task, or two
  schedules) both hold the parent's row lock from claim deletion, so both requesting the DROP
  lock would deadlock. The prune takes a transaction-scoped advisory key on the parent's OID just
  before locking; a cleanup that finds it taken stops its partition pass and still commits its
  claim cleanup. The owner-owned routine takes the key on behalf of authorized callers.
- **Successful drops hold their locks until the transaction ends**, and the advisory key with
  them. Each maintenance step owns and commits its transaction, and refuses nested
  calls. Direct routine callers must commit promptly.
- **Why empty months stay attached.** Ordinary short transactions never starve the prune: once
  its lock request is queued, new work queues behind it. Only a lock holder that outlasts the
  budget does, such as a session idle in a transaction, a long report, or a backup. Under
  generic prepared plans, any open transaction that read the payload table holds every
  partition. Find holders with:

  ```sql
  SELECT l.pid, l.mode, a.state, now() - a.xact_start AS xact_age
  FROM pg_locks l LEFT JOIN pg_stat_activity a USING (pid)
  WHERE l.relation = 'your_schema.ash_onetime_response_payloads'::regclass AND l.granted
  ORDER BY xact_age DESC NULLS LAST;
  ```

  Bound them with `idle_in_transaction_session_timeout` and statement timeouts for reporting
  roles, and schedule the prune clear of backups. Retention does not depend on the drop (claim
  cleanup deletes expired payload rows); an unpruned month costs an empty table and its index.
  After lowering retention, months written under the old horizon stay occupied at the front of
  the oldest-first window; raise `partition_limit` (up to 128) to reach newer empty months.
- **Cleanup requires READ COMMITTED.** Under REPEATABLE READ the prune's snapshot predates
  its lock, so a row committed while the lock waits would be invisible to the count;
  cleanup refuses with `:unsupported_isolation` like every claim path.
- **`roll_partitions` copies the parent's ENABLE/FORCE row-security settings and full
  policy set onto every partition it creates.** The maintenance upgrade also makes child
  ACLs owner-only and audits effective table and column privileges. Runtime DML uses
  the parent, whose policies govern; granting runtime access to children is refused.
- **Children that already exist when you enable RLS must be brought in line once** —
  the copy runs at creation, not retroactively. Include this in the same migration that
  enables RLS on the parent (the `_default` partition and the install-time months
  included):

  ```sql
  DO $copy$
  DECLARE child regclass; r record; roles text; cmd text; using_part text; check_part text;
  BEGIN
    FOR child IN
      SELECT c.oid::regclass FROM pg_inherits i
      JOIN pg_class c ON c.oid = i.inhrelid
      JOIN pg_class p ON p.oid = i.inhparent
      JOIN pg_namespace n ON n.oid = p.relnamespace
      WHERE n.nspname = 'your_schema' AND p.relname = 'ash_onetime_response_payloads'
    LOOP
      EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', child);
      EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', child);
      FOR r IN SELECT * FROM pg_policies
               WHERE schemaname = 'your_schema'
                 AND tablename = 'ash_onetime_response_payloads'
      LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_policy
                       WHERE polrelid = child AND polname = r.policyname) THEN
          roles := coalesce((SELECT string_agg(quote_ident(m), ', ') FROM unnest(r.roles) AS m), 'PUBLIC');
          cmd := CASE r.cmd WHEN 'ALL' THEN '' ELSE 'FOR ' || r.cmd || ' ' END;
          using_part := CASE WHEN r.qual IS NULL THEN '' ELSE 'USING (' || r.qual || ') ' END;
          check_part := CASE WHEN r.with_check IS NULL THEN '' ELSE 'WITH CHECK (' || r.with_check || ')' END;
          EXECUTE format('CREATE POLICY %I ON %s AS %s %sTO %s %s%s',
                         r.policyname, child, r.permissive, cmd, roles, using_part, check_part);
        END IF;
      END LOOP;
    END LOOP;
  END
  $copy$;
  ```
- **The `_default` partition is load-bearing for the prune's race safety**: an insert that
  arrives while a partition is being dropped blocks, then routes there (dropping `_default`
  converts that into an insert error — still fail-closed, but noisier).
- **A DDL audit tool or event trigger that blocks `ALTER TABLE`** makes the prune keep
  every partition (reason `:ddl_blocked`) without failing cleanup. A hook reapplying FORCE
  similarly refuses with `:force_reapplied`.

## Key rotation

Token verification resolves material by the signed key identifier. Add a new key before
using it to sign. Retain every old verification key until the last token it signed is outside
`max_age + clock_skew`, then remove it. An unknown key identifier fails verification; never
fall back silently to a different key.

The supported runtime is Elixir `~> 1.20` (verified on 1.20.5; this admits later 1.x releases
and excludes 2.0 or newer) and Erlang/OTP 28 or 29 with Ash `>= 3.38.1 and < 4.0.0`,
AshPostgres `~> 2.15 and >= 2.15.2`, DBConnection `~> 2.10 and >= 2.10.3`, Postgrex
`~> 0.22 and >= 0.22.4`, and PostgreSQL 17 and 18. Work and qualification run the whole suite
on the checked PostgreSQL 18 platform engine and the pinned upstream PostgreSQL 17 compatibility
image, with matching client tools for dump/restore. Release checks use the platform engine.
Hosts using the optional Plug integration need `~> 1.20 and >= 1.20.4`. The optional installer
HTTP closure is constrained to Mint
`~> 1.10 and >= 1.10.2`. The generated maintenance SQL uses PostgreSQL 17's `MAINTAIN`
privilege checks and revocations. Release checks include the full suite, mutation matrix, executable
Livebooks against PostgreSQL, warnings-as-errors documentation, exact Hex archive inspection,
and an unpacked zero-configuration consumer, all run on the runtime pinned in `.tool-versions`;
see [CONTRIBUTING](../CONTRIBUTING.md).
