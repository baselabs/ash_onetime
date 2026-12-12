<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Operational runbooks

Use these procedures to diagnose admission backlogs, partition failures, pool saturation,
and a restore that rewinds the PostgreSQL ledger. Use a database connection authorized for
the operation and substitute your installation schema for `:prefix` in SQL examples.

## Processing backlog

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
See [Maintenance](../topics/operations/maintenance.md) for eligibility.

## Stalled or discarded maintenance jobs

**Symptom.** A stalled or discarded job on `ash_onetime_maintenance` can delay cleanup
or leave a gap in monthly coverage. Inspect the job error and the live install status.

**Diagnose.** Query stalled and discarded jobs.

```sql
SELECT state, attempt, max_attempts, inserted_at, discarded_at, args
FROM oban_jobs
WHERE queue = 'ash_onetime_maintenance'
  AND ((state = 'discarded' AND discarded_at > now() - interval '24 hours')
    OR (state = 'available' AND inserted_at < now() - interval '1 hour'))
ORDER BY inserted_at DESC;
```

Use the default partition count together with reported monthly coverage.
Claim cleanup can lower the count while coverage still has gaps.

**Remediate.** Correct the reported cause and run the install pass.

```sh
mix ash_onetime.doctor --live --install MyApp.Onetime
mix ash_onetime.maintain --install MyApp.Onetime
```

Verify the schedule with `AshOnetime.Test.assert_maintenance_configured/2` and recheck
coverage and the default partition count. Use [Pool saturation](#pool-saturation)
if lock waits or checkout failures recur.

## Partition maintenance lock contention

**Symptom.** Prune reports a `:lock_unavailable` refusal or roll fails with
`:lock_unavailable`. Empty months remain attached or forward monthly coverage stops
advancing. Claim cleanup still enforces retention: the cleanup step commits before prune
runs, so a prune refusal never undoes it. A permanent refusal (`:force_reapplied`,
`:not_owner`, `:not_plain_child`, `:missing` or `:ddl_blocked`) is not lock contention; it
appears in the prune step's `refusals` and needs the schema fixed, not a quieter window.

**Diagnose.** Replace `your_schema` and run this query during the maintenance window.

```sql
SELECT l.pid, l.virtualtransaction, l.mode, a.state,
       clock_timestamp() - a.xact_start AS transaction_age
FROM pg_catalog.pg_locks l
JOIN pg_catalog.pg_partitioned_table p ON l.relation IN (p.partrelid, p.partdefid)
LEFT JOIN pg_catalog.pg_stat_activity a ON a.pid = l.pid
WHERE p.partrelid = 'your_schema.ash_onetime_response_payloads'::regclass
  AND l.database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
  AND l.locktype = 'relation' AND l.granted
ORDER BY transaction_age DESC NULLS LAST;
```

An idle transaction, a report, or a backup can hold these locks. A prepared transaction
can hold them with no backend PID. If the holders change between runs, check direct
child readers and the maintenance role's statement timeout. A timeout during sampling
also produces a transient refusal.

**Remediate.** Let the holder finish or schedule maintenance outside the reporting or
backup window. Set reporting-role statement and idle-in-transaction timeouts to suit
that work. If normal transactions persist past the prune observation window, review
the [prune lock budget](../topics/operations/row-level-security.md#pruning-with-a-busy-parent).
Run the install pass again and use live status to confirm coverage and DEFAULT backlog.

## Pool saturation

**Symptom.** `[:ash_onetime, :store_uncertainty]` with `result_class: :worker_timeout`
climbing, or `:checkout_unavailable` (`[:ash_onetime, :untracked_execution]` may follow for
opted-in idempotency). An independent claim worker needs a second checkout while the
request holds its connection. When those checkouts wait, the latency and rate of
worker timeouts can rise together.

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
`:worker_timeout` (see [Telemetry](../topics/operations/telemetry.md)). A rising share is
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

Watch `:queue_time` on the repo's query event to measure checkout waits. Queries on an
already-held connection may omit it. Tally total checkouts and slow checkouts with
`:counters`.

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

An anonymous telemetry handler may emit a performance warning at attachment. Adjust
the example's 50 ms threshold to your latency budget. A rising share of slow checkouts
alongside `:worker_timeout` indicates checkout pressure. PostgreSQL session counts
include idle pooled connections and connections from other processes.

The default Ecto event name for `MyApp.Repo` is `[:my_app, :repo, :query]`. Use the
actual telemetry prefix if the repository overrides it.

**Remediate.** Raise the pool size to accommodate the `(N+1)` checkout pattern for the
expected concurrency of DPoP-protected endpoints:

```elixir
config :my_app, MyApp.Repo, pool_size: 20  # was 10, for example
```

For `:disconnected`, check connection churn, the load balancer, and PostgreSQL health.
For `:unknown`, inspect worker diagnostics for the unconfirmed dispatch outcome.

## Trigger modes during restore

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

The destination keeps its own `ash_onetime_nonce_cleanup_bound` row. Read the source's
`cutoff` before dumping and exclude the bound's data with
`--exclude-table-data=SCHEMA.ash_onetime_nonce_cleanup_bound`. After the restore, and before
nonce admission resumes, pass the source cutoff to
`ash_onetime_raise_nonce_cleanup_bound(timestamptz)` as the maintenance role. The bound then
keeps the greater of the two cutoffs. A full restore carries the source row itself.
Keep the bound out of logical replication publications: it accepts updates only under its
advisory key, and a replicated nonce claim delete already moves the subscriber's bound.

## Database restore

Review the restore point before restoring a backup or snapshot. A restore removes
claims committed after that point, so those keys can become eligible for admission again.

- **One-time nonces:** a proof whose spend committed after the restore point becomes
  spendable again until its acceptance window closes.
- **Idempotency:** a retry can execute a second time when its completed claim is lost.
  An external retry gets a new claim UUID, so reconciling the old peer effect requires
  a business identity that survives the restore.
- **Cross-system disagreement:** external systems (payment providers, webhook targets)
  remember effects the restored store has forgotten. The application's own logs and the
  peers' records for the post-restore-point period are the source of truth for what actually
  happened.

Establish the restore point. Use application and peer ledgers to identify effects
that succeeded after it.

**Remediate.**

1. Choose a restore point immediately before the incident when available.
2. If previously spent proofs can still be accepted, block redemption at the application
   boundary until their windows close.
3. Reconcile external effects: for every post-restore-point effect, confirm against the peer
   whether it happened using a business identity that survives the restore. The recover
   protocol helps only while the original claim and its operation key survive. A restored-away
   claim receives a new key on retry, so the library cannot reconcile it automatically.
4. Run `mix ash_onetime.maintain --install MyApp.Onetime` after the restore.
   Check coverage and the default partition count as in
   [Stalled or discarded maintenance jobs](#stalled-or-discarded-maintenance-jobs).
5. Resume scheduled maintenance after verifying trigger modes and readiness.

Scope reconciliation to every schema or logical partition whose claims changed in the restore.
