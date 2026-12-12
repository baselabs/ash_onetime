<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Telemetry

Monitor protected actions using AshOnetime's point events. The measurements and
metadata describe classified outcomes without carrying application values.

## Admission events

Each event below carries metadata with `:strategy`, `:resource`, `:action`, and
`:result_class`. Durations are in native time units. Strategies are `:idempotency`
and `:one_time_nonce`.

| Event | Measurements | `result_class` values |
| --- | --- | --- |
| `[:ash_onetime, :admission]` | `:duration` | `:admitted` `:rejected` `:failed` |
| `[:ash_onetime, :conflict]` | `:count` (always 1) | `:complete` `:processing` `:nonce_used` `:malformed` |
| `[:ash_onetime, :replay]` | `:duration` | `:returned` `:rejected` |
| `[:ash_onetime, :fingerprint_mismatch]` | `:count` (always 1) | `:rejected` |
| `[:ash_onetime, :verification]` | `:duration` | `:verified` `:rejected` `:timeout` |
| `[:ash_onetime, :encoding]` | `:duration` | `:stored` `:rejected` `:rollback` `:failed` |
| `[:ash_onetime, :cache]` | `:count` (always 1) | `:hit` `:miss` `:stale` `:corrupt` `:failure` `:timeout` `:stored` `:expired` `:oversized` `:disabled` |
| `[:ash_onetime, :cleanup]` | `:count` | `:responses_expired` `:claims_deleted` `:partitions_dropped` `:partitions_created` `:partitions_kept` |
| `[:ash_onetime, :reap]` | `:count` | `:claims_reaped` |
| `[:ash_onetime, :external_recovery]` | `:duration` | `:processing_committed` `:execute_succeeded` `:recover_succeeded` `:absence_proven` `:outcome_unknown` `:external_effect_unavailable` `:outcome_unrecorded` `:finalize_locked` `:replayed` |
| `[:ash_onetime, :store_uncertainty]` | `:count` (always 1) | `:sent` `:unknown` `:disconnected` `:lock_timeout` `:worker_timeout` |
| `[:ash_onetime, :untracked_execution]` | `:count` (always 1) | `:checkout_unavailable` |

## Maintenance events

`AshOnetime.Maintenance.run/2` and the scheduled runner emit
`[:ash_onetime, :maintenance, :step]` once per step and schema. Measurements are the
step's `:duration` in native units plus its counts: `:responses_expired`, `:idempotency`
and `:nonce` for cleanup, `:reaped` for reap, `:partitions_created` for roll, and
`:payload_partitions` and `:payload_partitions_kept` for prune. Metadata carries `:install`,
`:prefix`, `:step` and `:outcome` (`:ok`, `:skipped` or `{:error, error}`).
`AshOnetime.Maintenance.status/2` emits `[:ash_onetime, :maintenance, :status]` with
`%{schemas: count}` and `:install`, `:ready?`, `:refused?` and `:reasons`. The
`[:ash_onetime, :cleanup]` and `[:ash_onetime, :reap]` events above are not emitted by
`AshOnetime.Maintenance.run/2` or the scheduled runner, so dashboards for scheduled
maintenance read the step event.
`AshOnetime.Telemetry.attach/0` does not forward the maintenance events.

## Store diagnostics

`[:ash_onetime, :uncertain_exception]` reports an exception from the committed-claim
transaction. It emits `%{count: 1}` with `:strategy`, `:phase`, and `:exception`.
The exception value is the exception module. Request values, exception messages, and
stack traces stay outside the event.

## Metrics handler

To consume the original events, define metrics in your application's
`Telemetry.Metrics` setup. For example, these definitions use the admission event.

```elixir
import Telemetry.Metrics

[
  summary("ash_onetime.admission.duration",
    tags: [:strategy, :resource, :action, :result_class],
    unit: {:native, :millisecond}
  ),
  counter("ash_onetime.admission.count",
    event_name: [:ash_onetime, :admission],
    measurement: :duration,
    tags: [:strategy, :resource, :action, :result_class]
  )
]
```

To consume the normalized metric events instead, call `AshOnetime.Telemetry.attach/0`
at application startup. It forwards all 13 events as `[:ash_onetime, event, :metric]`
with the original metadata. Attach your reporter or custom handler to those names.
Use matching `:name` options on `attach/1` and `detach/1` for a scoped handler.

## Operational signals

| Signal | Meaning |
| --- | --- |
| `:admission` with `:failed` | Admission failed. Check PostgreSQL and the connection pool. |
| `:conflict` with `:processing` | A key is already in use or an external claim lock timed out. |
| `:store_uncertainty` | Dispatch or transaction outcome could not be confirmed. Investigate checkout, lock, worker, and connection failures. |
| `:external_recovery` with `:outcome_unknown` or `:outcome_unrecorded` | Reconcile the existing peer operation. See [External effects and recovery](../admission/external-effects.md). |
| `:untracked_execution` | A local idempotent action configured to execute untracked ran after `:checkout_unavailable` with `admission_dispatch: :not_started` and `transaction: :not_applicable`. |

Use the application's own tracing boundary for start and stop correlation. Keep
exception payloads, keys, tokens, and response values out of trace metadata.
See [Operational runbooks](../../how-to/operational-runbooks.md) for investigation steps.
