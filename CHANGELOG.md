<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Changelog

All notable changes to this project are documented in this file.

## Unreleased — 2.0.0

- Nonce cleanup can no longer reopen a spent proof when the database clock runs ahead of
  the acceptance clock or later moves back. Each store keeps a nonce cleanup bound that
  cleanup moves to its cutoff before deleting. Admission refuses a proof whose acceptance
  deadline (`issued_at + max_age + clock_skew + cleanup margin`) is at or before the bound
  with `:invalid_nonce_window`. A direct delete of a claim above the bound is refused, a
  trusted replica delete moves the bound first, and the nonce guard refuses claim updates
  outside a trusted replica session. Fresh installs and the external-state migration create
  the bound; trust refuses a bound without its row, and maintenance status reports it as
  `nonce_cleanup_bound`. The `ash_onetime_raise_nonce_cleanup_bound(timestamptz)` routine
  hands over a cutoff recorded elsewhere and never lowers the bound.
- Maintenance status reports capped cleanup and DEFAULT counts, per-store backlog
  ages, and partition coverage on the UTC write calendar. Install refreshes emit
  retention gauges and report when the observation is unavailable.
- Use `--status-role-config OTP_APP:KEY` to grant status access from each installation's
  deployed list of PostgreSQL roles. With Igniter, `--status-role` writes application
  configuration. Both paths put only a configuration reference in the migration.
- Move guides into the Ash documentation layout and document the 1.x to 2.0.0 upgrade,
  including deployment role configuration and maintenance scheduling.
- Prune keeps occupied months without locking the payload parent. Before taking the parent
  lock, prune and roll detect persistent holders of the parent or DEFAULT and report
  `:lock_unavailable`.
- Maintenance skips a step when another transaction holds its per-schema key and
  continues with the remaining work. Context-boundary appends take the legacy
  two-integer key before the bigint key so 1.9.2 and 2.0 writers serialize during rolling upgrades.
- Check documentation archives for stale pages, missing relative targets, and broken anchors.
- Publish the qualified Hex archives through workload identity and verify the served bytes.
- `executing_only` validates return fields through Ash NewTypes, every union member,
  and arrays of those types.
- A context-boundary change reads each reference from its declared Ash argument or attribute.
  Missing references refuse the action. Boundary appends, admission, completion and hold release
  forward the changeset timeout to caller-owned SQL. Direct boundary appends accept `:timeout`.
- Protected generic Reactor actions retain Ash's runner and input checks. Resource declarations
  validate option shapes through Spark and report the fact-table declaration's source location.
  The formatter exports the extension's DSL calls for consumers.
- Error leaves carry Ash's invalid, forbidden, framework or unknown class according to the
  failure. Package codes and fixed messages remain stable. The HTTP guide maps unavailable
  outcomes to 503 and persisted-response and signing faults to 500.
- The ETS cache requires a positive entry cap. Cache startup returns Spark option errors. Token
  verification, Plug initialization and action changes reject unknown options. Malformed
  boundary option lists return `:invalid_request`.

- Raise the Ash security floor to `>= 3.40.1 and < 4.0.0` for the policy fixes in
  [EEF-CVE-2026-126333](https://cna.erlef.org/osv/EEF-CVE-2026-126333.html), [EEF-CVE-2026-135701](https://cna.erlef.org/osv/EEF-CVE-2026-135701.html),
  [EEF-CVE-2026-137159](https://cna.erlef.org/osv/EEF-CVE-2026-137159.html), [EEF-CVE-2026-140867](https://cna.erlef.org/osv/EEF-CVE-2026-140867.html),
  [EEF-CVE-2026-137446](https://cna.erlef.org/osv/EEF-CVE-2026-137446.html), [EEF-CVE-2026-141127](https://cna.erlef.org/osv/EEF-CVE-2026-141127.html) and
  [EEF-CVE-2026-118894](https://cna.erlef.org/osv/EEF-CVE-2026-118894.html). This floor also includes the `Ash.Type.Keyword` input validation
  fix for [EEF-CVE-2026-120299](https://cna.erlef.org/osv/EEF-CVE-2026-120299.html) and the keyset pagination cursor fix for
  [GHSA-m5v6-3qwf-6w9r (CVE-2026-124283)](https://github.com/ash-project/ash/security/advisories/GHSA-m5v6-3qwf-6w9r).
- Raise the AshSql security floor to `~> 0.9 and >= 0.9.1` for
  [EEF-CVE-2026-128360](https://cna.erlef.org/osv/EEF-CVE-2026-128360.html), which let an aggregate given a tenant read
  another tenant's rows.

- Require DBConnection `~> 2.10 and >= 2.10.3` for
  [EEF-CVE-2026-133555](https://cna.erlef.org/osv/EEF-CVE-2026-133555.html), which affects
  logging on forged database streams.
- Require optional Plug `~> 1.20 and >= 1.20.4` for the multipart length fix in
  [EEF-CVE-2026-120287](https://cna.erlef.org/osv/EEF-CVE-2026-120287.html).
- Require Postgrex `~> 0.22 and >= 0.22.4` for the stream comment fix in
  [EEF-CVE-2026-66838](https://cna.erlef.org/osv/EEF-CVE-2026-66838.html) and the earlier
  notification channel fixes in
  [EEF-CVE-2026-32687](https://cna.erlef.org/osv/EEF-CVE-2026-32687.html) and
  [EEF-CVE-2026-58225](https://cna.erlef.org/osv/EEF-CVE-2026-58225.html).

- `AshOnetime.Changes.ReleaseHold` resolves the hold's schema and connection as the protected
  action that placed it would, including a trusted `data_layer` schema override on create. A new
  optional `:action` names that action. It is required when the resource's hold protections
  resolve to more than one target.

- Declare the development version only in `mix.exs`; check documentation claims against it,
  distinguish unpublished guides from HexDocs, and refuse pre-release publication.

- Verify PostgreSQL 17 and 18 in Work and qualification: the whole suite runs on the
  PostgreSQL 18 platform engine and a digest-pinned upstream PostgreSQL 17 lane with
  matching dump/restore clients. The compatibility declaration owns the major, image and
  client pins; both lanes enforce disposable isolation, SCRAM and unconditional cleanup.
- Maintenance shape capture reads native constraint enforcement on both supported
  PostgreSQL majors. Catalogs without `conenforced` have enforced constraints; catalogs
  carrying the flag retain it, and disabling a CHECK constraint refuses maintenance.

- Cleanup telemetry includes `:responses_expired`, the number of response payloads expired
  at their response deadline; claim cleanup follows its separate retention deadline.
  External recovery includes `:outcome_unrecorded` when its independent outcome write cannot
  be confirmed and the recovery point remains protected.
- External recovery points survive reap, cleanup, response expiry, prune, roll and ordered
  migration rollback. Locality is fixed at insertion; only local processing claims reap.
  External dispatch grants a committed attempt, reclassifies it under the caller lock and
  binds completion to that attempt. Independent per-attempt outcome records survive aborted
  caller transactions and cascade only when their claim is removed.
- `response_retention` defaults to `retention` and may shorten the replay lifetime. Expiry
  preserves the claim and fingerprint; matching retries return `:response_expired` (410).
  Cache entries end at the response deadline, and holds preserve both claim and response.
- External-state upgrades journal all six replaced routines, including their live owner,
  settings and EXECUTE grants, in an owner-only relation. Rollback restores that exact state
  and refuses a missing or incomplete journal. Its refusal reads the complete claim set under
  FORCE RLS and preserves the original security flags. Every migration scope restores the
  migrating role before Ecto updates its migration journal.
- Before optional maintenance is installed, external-state maintenance steps have owner-only
  EXECUTE. Maintenance grants its declared operator role; only the invoker visibility helper
  grants PUBLIC EXECUTE. The private routine schema remains owner/maintainer only. Claims,
  nonce and payload partitions refuse all non-owner table and column grants; outcome
  partitions retain their append-only worker privileges.
- Existing installations require operation-hold and external-state upgrades before
  maintenance. Generation orders the migrations and refuses missing prerequisites. Upgrades
  authenticate historical keys and constraints; ordered rollbacks lock before refusing
  unresolved external claims or incompatible expired responses. Missing state returns
  `:install_mismatch` before a claim write. Rolling request traffic is supported from v1.9.2;
  stop 1.x maintenance before migrating.

- Mutation checks attribute each failure to its own test, file and assertion. Structured
  ExUnit records prevent a test name and assertion from unrelated failures from proving a
  mutation killed; new entries can pin the exact assertion line.
  The enforcing-site inventory covers rendered installs, upgrades and library classifications;
  it refuses missing markers or manifest rows. Native catalog comparison checks constraints,
  trigger modes, policies, routine settings and privileges on plain and hash installations.

- Store failures are classified by SQLSTATE class on every store path. A canceled statement,
  serialization failure, deadlock, resource exhaustion or system error is the retryable
  `:store_failure` (503), not `:store_invariant` (500). A connection exception, session
  termination or server shutdown is `:disconnected`, and statement completion unknown
  (`40003`) is `:dispatched_unknown`; both emit `store_uncertainty`. Integrity, contract and
  configuration faults stay `:store_invariant`.
- The worker that commits an external-effect claim bounds its own transaction at its 30-second
  deadline. It used the host repo's `:timeout`, so with Ecto's 15-second default a slow claim
  failed as `:store_invariant` before the deadline and lock waits above 15 seconds were never
  honored. The external-effects guide explains how to size the action's transaction timeout.
- The reference ETS cache holds its entry cap under concurrent writers. Writes go through
  the owning process, so the cap check, eviction and insert are one step; replacing a
  present key evicts nothing else; lazy expiry deletes only the expired row; and a write
  with the cache process stopped returns `{:error, :unavailable}`. Reads stay concurrent.
- **Executing-only values.** An idempotency protection can declare `executing_only` names,
  produced by an `AshOnetime.Producer` (`produce`) or returned by an external effect's
  `execute/3` as `{:ok, peer_result, values}`. `AshOnetime.deliver/2` runs the action and
  returns the values beside the Ash result in `%AshOnetime.Delivery{}`: `:executed` with every
  value, `:replayed` or `:recovered` with none. The values are sealed when produced to a key
  that exists only inside the `deliver/2` call, and never reach a row, the cache, a hold,
  telemetry, logs, errors or a replay. A value opens only after the store holds the
  committed completion of the call's claim. New refusals: `:executing_only_requires_call`
  (the action was run without `deliver/2`), `:executing_only_in_transaction` (called inside
  an open transaction), `:executing_only_refused` (a bulk subject, a subject not built for its
  action, or a call Ash would run in another process); and failures
  `:executing_only_invalid` (the producer broke its contract) and `:executing_only_lost` (the
  value cannot be delivered). The verifier refuses a name also in `fields` or naming a field
  of the returned resource, a strategy other than fail-closed idempotency, a missing
  producer, duplicate names, and an update or destroy with `require_atomic? true`. A generic
  action returning a resource stores the `fields` of the returned resource and replays it as
  a loaded record.
- **Delivery timing boundary.** Sealing and opening time, envelope length and external
  recovery duration can depend on value length. The security guide states timing, native
  interiors and runtime resource statistics as limits of the confidentiality guarantee.
- **Delivery review fixes.** Existing CRUD and generic response contracts retain their
  frozen digests; only generic resource projections bind the returned resource. Exit-boundary
  inventories cover OTP 28.5 and 29.1.2, and comparisons retain semantic values, settings,
  frame arguments and event multiplicities. Key-custody controls cover real ETS and
  persistent-term writes. Missing local completion does not prove an external effect
  rolled back: recovery can find the committed peer effect without delivering a value.
- **Response `fields` text.** The DSL documentation states that the first tracked caller
  also receives only the `fields` projection.
- External completion restores the caller's lock timeout after non-aborting invariant
  errors as well as successful writes. Trust and the operation-hold upgrade find fact
  triggers in every schema by function identity. The security guide explains consumer
  objects in the containment roots and authenticated column defaults.
- External completion and hold release restart retention using elapsed seconds across
  daylight saving changes in any session `TimeZone`. Calendar interval addition could
  shorten or lengthen the window by an hour. Release still preserves a later deadline.
- External completion bounds payload INSERT and claims UPDATE with the protection's lock
  timeout, restores the caller's timeout after success, and returns `:request_in_progress`
  on contention while retaining the processing claim.
- Claims and nonce DELETE guards and fact append-only triggers fire ALWAYS on parents and
  partitions. The mandatory operation-hold upgrade updates existing and renamed fact
  triggers by function identity. Trusted replica writers bypass DELETE guards without
  repeating payload deletion; other writers keep the origin rules and fact triggers refuse
  every mutation. Catalog-qualified authority checks also protect legacy invoker guards
  from writer search-path shadowing. Trust refuses other firing modes and the live doctor
  names each trigger.
- Maintenance audits containment through every dependency, internal part and extension
  member, without an OID cutoff, and checks all containing schemas and accepted owners'
  holders. Trust and the live doctor refuse event triggers with untrusted function owners
  or holders, including disabled and login triggers. The live doctor also refuses
  owner-equivalent runtime roles; run it for each runtime role after migration or restore.
  The security guide states the extension-script and DROP DATABASE trust boundaries.

- Maintenance ships an effective-authority audit in 2.0.0. It refuses forbidden
  table and column privileges held by any non-predefined role, and predefined
  authority reachable through any membership, including ADMIN without INHERIT or
  SET. It also refuses SET or ALTER SYSTEM on `session_replication_role`, membership
  in `pg_create_subscription`, and database subscriptions with untrusted owners.
  SELECT on owner-only relations remains refused because existing children do not
  guarantee the root's RLS state and policies. Fresh installs and upgrades from
  shipped releases embed this audit; maintenance has not previously shipped.

- External replay and finalize claim loads use the protection's lock timeout and return
  `:request_in_progress` on contention. Each load locks the claim, then reads claim, payload
  and outcome in a new statement. It restores the caller's timeout after that joined read,
  before callbacks or later writes.

- **Replay relationships.** Replay admission clears all pending relationship changes,
  including caller-managed relationships and belongs-to inputs, across create, update,
  and destroy. A relationship change added later refuses with
  `:replay_relationship_change` and explicitly rolls back, even with
  `rollback_on_error?: false`; generic completion carries the same backstop. Fresh
  relationship execution and compile-time lifecycle refusals are unchanged. The replay
  guides explain caller hooks and the caller-owned Transaction path. On a replay,
  any error rolls back everything the replay wrote, whatever `rollback_on_error?`
  says, and preserves the original error. Real result-authorization tests use the
  test-only `simple_sat` dependency.
- **Key custody.** Token signing and verification take `AshOnetime.KeyCustody` and
  `custody_context:`. `KeyCustody.Local` accepts algorithm-tagged, purpose-specific
  material. External holders can retain signing keys without exporting them. The old
  material-resolution token API is removed; existing token bytes still verify.
- **Callback containment.** The OTP application supervises unlinked, monitored custody,
  verifier and minter workers with a configurable 5,000 ms default and 30,000 ms ceiling.
  Deadlines kill and flush workers. Closed custody errors and allowlisted verification
  errors keep their distinctions with fixed messages and empty details; malformed results
  and failed workers report contract violations. Effect callbacks keep their transaction.
- **Custody conformance.** A portable suite checks RFC 4231/RFC 8032 known answers,
  reference-signer interoperability, purpose/algorithm binding and signature tampering.
- **Canonical format 1.** `AshOnetime.Canonical.format/0` returns `1` and `bounds/0`
  returns the six limits its `:limit_exceeded` errors name. The moduledoc states the
  format 1 grammar, bounds and stability rule: format 1 bytes never change. The package
  ships immutable vectors at `priv/vectors/canonical-1.json` with accepted values, their
  bytes and SHA-256 fingerprints, each bound's rejection, and byte strings a decoder must
  refuse. An independent implementation authored them; the test suite checks every one
  against the encoder, `AshOnetime.Fingerprint` and the decoder. The fingerprint docs
  name the real `:fingerprint_too_large` error shape.


- `AshOnetime.Install` binds admission to a supervised Repo and schema registration.
  `AshOnetime.Maintenance` runs the four steps with a separate budget for each schema and reports readiness.
  Admission returns `:maintenance_undeclared`, `:install_mismatch`, `:maintenance_overdue`
  or `:maintenance_unverified` when the install and its database verdict cannot admit work.
- `mix ash_onetime.maintain` and `AshOnetime.Oban.MaintenanceWorker` replace the prune,
  reap and roll-partitions Mix tasks and the three former Oban workers. The live doctor
  reads the install verdict. Migration role settings resolve at migration time from
  configuration references. The literal role flag and the zero partition limit are removed.
- `AshOnetime.Error.category/1` and `http_status/1` expose the closed error catalog.
  `:outside_window` describes a well-formed proof outside the window. `:clock_fault` describes
  a trusted clock fault. `:lock_unavailable` is unavailable (503).
- Maintenance audits EXECUTE in its dedicated routine schema and refuses SET-only
  access to MAINTAIN holders. Upgrades always compare existing tables against a fresh
  reference, including when old package routines have been dropped.
- Maintenance moves into per-schema owner-owned functions with fixed search paths,
  bounded arguments, READ COMMITTED checks, owner-scoped policies, catalog checks,
  ACL resets, and transactional step records. PostgreSQL privilege refusals surface as
  `:maintenance_not_permitted`.
- The roll recovers up to 24 historical and forward months per call from `_default`,
  preserves rows and FORCE flags, and resets every new child's table and column grants.
  `ash_onetime.gen.roll_forward` is removed; the roll performs recovery.
- `ash_onetime.gen.migrations --maintenance --role-config OTP_APP:KEY` generates the
  upgrade after operation holds. Exact relation shapes use stored node trees captured from
  package DDL on the same PostgreSQL server. Package routines are checked by identity and
  definition digest. Recursive locks precede checks; effective MAINTAIN is refused.
  Routines use an owner-owned schema with an effective CREATE audit and no runtime owner
  membership. Executable routine metadata and publication row filters are checked too.
- Maintenance accepts stock PostgreSQL logical restores by excluding only the inert
  `connoinherit` flag on leaf-partition PRIMARY KEY, UNIQUE and EXCLUDE constraints from
  exact shapes. DEFAULT recovery retains the LIKE-copied primary key for ATTACH to adopt.
- `:maintenance_statement_timeout_ms` stays a per-statement PostgreSQL cap.
  The install's `run_timeout_ms` and `status_timeout_ms` give each schema a fresh client budget.
- Store queries arm PostgreSQL before dispatch so the server can cancel before Ecto's deadline.
  A maintenance cancellation returns `:maintenance_timeout` and rolls back the step.
  Maintenance refuses caller-owned transactions with `:in_transaction`.
- `installed_at` records install-row creation time; deadlines begin no later than commit.
  Prune and roll start their lock budgets at the long-holder gate. A slow catalog audit or
  plan no longer reports `:lock_unavailable` with no lock holder present.
- The maintenance upgrade accepts complete schemas generated by every shipped install,
  including the original roll-forward and logical-partition upgrade paths. It validates
  roots and children before converting historical primary keys and CHECKs to fresh-install
  equality, preserving data and exact trust through PostgreSQL 18 dump/restore. Historical
  templates and generators replace approximate upgrade fixtures.

### Fixed

- Context-boundary reads return facts and a cutoff from one PostgreSQL snapshot. A matching
  fact committed after that snapshot makes a conditional append return `:context_changed`.

### Prepared as 1.10.0; never published

The following work was prepared as 1.10.0 and never published; it is part of 2.0.0.

**Upgrade action required for existing installations.** Apply the operation-hold,
external-state, and maintenance migrations before deploying 2.0.0. Verify readiness
with `mix ash_onetime.doctor --live --install MyApp.Onetime`. See the
[upgrade procedure](documentation/topics/operations/upgrading.md#database-migrations).

- **Operation holds.** `Transaction.complete/3` accepts `hold: reference`; the
  `AshOnetime.Hold` callback and idempotency `hold` option place the same hold on Ash
  action completions, including external effects. PostgreSQL retains held claims and their
  payloads until the caller releases them in its settling transaction.
- **Transactional release.** `Transaction.release/2` and `AshOnetime.Changes.ReleaseHold`
  release visible claims by a caller-chosen reference, restoring at least the normal retention
  window from release. Release obeys the caller's row security and requires READ COMMITTED.
- **Installation and upgrade.** Install templates include the hold CHECK, delete refusal,
  cleanup exclusion, and partial cleanup/release indexes. `--operation-hold` generates a
  reversible upgrade with concurrent index builds, hash-child attachment, and invalid-index
  recovery. The DEFAULT drain moves every payload of a month, held or not, and keeps its
  locator.
- **Hold visibility.** `Store.held_backlog/1` reports count and oldest admission age; the live
  doctor checks the new schema shape and prints the backlog with an explicit visible-row
  caveat when row security applies. Unreleased holds are retained forever by design.
- **Prune schema resolution.** Resolve the payload parent's namespace from its addressed
  relation, so an empty connecting-user schema first on `search_path` cannot silently skip
  pruning an installation in `public`. The DEFAULT drain and its monthly partition creation
  use that same authoritative namespace. Explicit prefixes remain authoritative.
- **Dependencies and toolchain.** The development lock moves to Ash 3.41.0, AshSql 0.9.2 and
  Spark 2.7.12, the floor lock to Ash 3.40.1, and the pinned toolchain to Erlang/OTP 29.1.2
  and Elixir 1.20.5. The published Ash and AshSql ranges change as the floor entries above
  describe.
- **Advisory scan.** CI scans `mix.lock` with osv-scanner, offline against the public Hex
  advisory database, and fails on any advisory affecting a locked version, or when the scan
  does not cover every `:hex` and `:git` lock entry.

## v1.9.2 — November 10, 2026

- **The partition prune no longer waits on the `_default` partition while holding the parent
  lock.** `DROP TABLE` of a partition also takes `ACCESS EXCLUSIVE` on the parent's default
  partition, so a `_default`-only holder (a direct reader, vacuum) could make the drop wait, with
  every tenant's payload traffic queued behind the held parent lock, for the rest of the budget.
  The prune now requests that lock with `NOWAIT` after the child lock; a busy `_default` keeps
  the candidate as `:lock_unavailable`.
- **Docs.** The operations guide explains how to run the prune around long transactions
  (backups, long reports, idle-in-transaction sessions). The idempotency livebook's maintenance
  section now describes the per-pass lock budget (it still described the 1.9.0 per-lock wait).

## v1.9.1 — November 10, 2026

- **One partition-prune pass can no longer stall every tenant's payload traffic once per
  candidate.** Each pending parent `ACCESS EXCLUSIVE` queues all payload reads and writes;
  1.9.0 retried it per candidate, so one run behind a long lock holder could stall traffic for
  `partition_limit × timeout` (8 × 2 s by default). `:partition_prune_lock_timeout_ms` (same
  default 2,000 and range 1–5,000) is now one budget for the whole pass: each parent lock waits
  only for what remains, and candidates left when it is spent are deferred to the next run
  without being counted. The child lock is requested with `NOWAIT`, because it is always
  requested while the parent is held; a busy child is kept as `:lock_unavailable`.
- **Overlapping cleanups no longer deadlock.** Both held the parent's row lock from claim
  deletion and then requested the DROP lock. The prune now takes a transaction-scoped advisory
  key on the payload parent's OID just before locking (owners only); a cleanup that finds it
  taken stops its partition pass and commits its claim cleanup.
- **Docs.** Retention is enforced by claim cleanup, which deletes expired payload rows in any
  partition including `_default`; partition drops only reclaim storage. ADR 0001 gains an
  amendment and the operations guide, upgrading guide, ADR 0005 and module docs that said
  `_default` payloads defeat retention are corrected. The telemetry contract table now lists
  `:partitions_kept` (shipped in 1.9.0). The operations guide's RLS child-policy migration
  snippet is fixed (it referenced an undeclared variable and never executed its `ALTER`s) and
  gains a lock-holder diagnosis query.

## v1.9.0 — November 10, 2026

- **The payload-partition prune now decides `DROP TABLE` as the table owner, inside a
  per-partition savepoint, and no consumer row-level-security configuration can make it
  drop a partition holding another tenant's rows.** Cleanup already has to run as the
  table owner under RLS (only the owner can DROP). Per past-retention partition it now
  takes the DROP's own `ACCESS EXCLUSIVE` parent lock before the child lock, re-verifies
  by OID that the relation is a
  plain-heap child of the schema's payload parent owned by the driver, applies an
  uncommitted `ALTER TABLE … NO FORCE ROW LEVEL SECURITY`, rechecks that FORCE is off,
  and probes emptiness with `SELECT EXISTS (SELECT 1 FROM <partition>)` with
  `row_security` disabled from before the ALTER through the probe. Both the FORCE gate and
  GUC are required defenses against consumer DDL hooks. The probe stops at the first live
  row, so an occupied partition never holds the parent lock for a full scan, and it
  resolves no function through the caller's `search_path`. PostgreSQL exempts the owner of
  a non-FORCEd table before it consults `row_security`, so the probe is unfiltered or errors — a mechanism (`check_enable_rls`),
  not a list of policy shapes: restrictive policies (direct, `TO PUBLIC`, or via group
  membership), missing permissive policies, and attached partitions without grants all
  resolve to kept-or-error, never a silently narrowed count. Empty ⇒ drop; otherwise (or
  on any error) rollback-to-savepoint — restoring FORCE invisibly to every other session —
  and the partition is reported as kept — counted in `payload_partitions_kept` on the
  cleanup result. Refusals are also counted by reason in `payload_partitions_refused`;
  only their sum is emitted as a `[:ash_onetime, :cleanup]` telemetry event with
  `result_class: :partitions_kept`. Proven by an adversarial matrix on PostgreSQL 18
  (non-superuser CREATEROLE owner, FORCE RLS, real migration output); see
  [Operations](documentation/topics/operations/row-level-security.md).
- **Behavior changes:**
  - **Cleanup now refuses to run outside READ COMMITTED** (`:unsupported_isolation`, like
    every claim path). Under REPEATABLE READ the prune's snapshot predates its lock, so a
    row committed while the lock waits would be invisible to the count — a data-loss race
    demonstrated live on PostgreSQL 18. Callers already inside a REPEATABLE READ or
    SERIALIZABLE transaction get a refusal instead of a prune.
  - **A refused partition prune no longer rolls back the whole cleanup.** Previously any
    prune error — including a non-owner worker's failed lock — aborted the claim and nonce
    deletes in the same transaction, wedging all retention cleanup until an operator
    intervened. Each partition now decides inside its own savepoint: refusals are recorded
    as kept and the run continues. `Store.cleanup/3`'s `{:ok, counts}` map gains
    `payload_partitions_kept` (all kept candidates, including ordinary occupied partitions)
    and `payload_partitions_refused` (reason-to-count map; existing keys are unchanged).
    The `:partitions_kept` telemetry event fires only for refusals.
  - **Prune lock waits are bounded** by `:partition_prune_lock_timeout_ms` (default 2,000 ms;
    valid range 1–5,000). Taking the parent's ACCESS EXCLUSIVE lock up front avoids the
    late DROP upgrade and parent-reader/child-lock deadlock. Timeout means kept with
    reason `:lock_unavailable`, retried next run; caller GUCs are restored.
  - The `:row_security_blocked` error code (introduced on this unreleased line) is removed:
    filtered-count errors now keep the candidate and appear in the refusal map instead
    of aborting cleanup.
- **`roll_partitions` keeps copying the parent's ENABLE/FORCE row-security settings and
  full policy set onto every partition it creates** (the `ash_onetime_prune` SELECT grant
  from earlier 1.9.0 drafts is gone with the rest of that apparatus). Child partitions are
  directly queryable by name — in the two-login model the runtime role holds default
  privileges on everything the owner creates — so the policy copy is what keeps a direct
  child read tenant-scoped. Pinned by a red test: a default-privileged runtime role reads
  a rolled child directly and sees only its tenant.
- **Consumer pattern for RLS installs:** run partition maintenance as the schema owner on a
  schedule (a CronJob using the migrator Secret is the established shape); an in-app
  worker running as a non-owner sets `partition_limit: 0` and cleanup keeps working for
  claims while partitions accumulate. See
  [Operations](documentation/topics/operations/row-level-security.md).
- **Raise the consumer AshSql floor to `~> 0.8 and >= 0.8.6`.** Versions
  [0.8.4](https://hex.pm/packages/ash_sql/0.8.4) and
  [0.8.5](https://hex.pm/packages/ash_sql/0.8.5) were retired for a query-cache security
  issue, fixed in [0.8.6](https://hex.pm/packages/ash_sql/0.8.6). Consumers locked below
  0.8.6 must update it; the exact-minimum consumer now compiles and audits 0.8.6, and
  both retired pins must fail resolution. No database migration is required.
- The context-boundary DSL and API introduced in v1.8.0 stay unchanged.
- Update the optional Oban lock from 2.24.1 to 2.24.2 after the release currency check;
  the consumer requirement remains `~> 2.23` and the integration remains optional.

## v1.8.0 — November 8, 2026

- **Add conditional-append context boundaries**: a resource that declares the
  `context_boundary` section is backed by an append-only fact table whose facts carry a
  monotonic `seq`, a `type`, and a `tags` array. `AshOnetime.Boundary.read/3` returns
  the matching facts plus the cutoff read at; `AshOnetime.Boundary.append_if/5` appends
  inside the caller's transaction only when no fact matching the query moved past that
  cutoff — a changed context answers `{:error, {:context_changed, max_seq}}`. Writers of
  one context serialize on tenant-scoped advisory locks per tag (sorted, so overlapping
  contexts cannot deadlock); writers with no tag in common never block.
- `AshOnetime.Boundary.Change` places the same append on a create action, composing with
  `onetime` protection so a retried idempotent request replays instead of appending
  again. Every call requires `:tenant` and fails closed without one.
- `mix ash_onetime.gen.migrations --fact-tables name,...` generates the fact-table
  migration (identity `seq`, GIN-indexed `tags`, tenant scoping, append-only trigger).
  Additive: existing behavior is unchanged and consumers that declare no
  `context_boundary` need no migration. See
  [Context boundaries](documentation/topics/admission/context-boundary.md).

## v1.7.0 — October 29, 2026

- **Ash security floor raised to `>= 3.37.2 and < 4.0.0`** for
  [EEF-CVE-2026-96581](https://cna.erlef.org/osv/EEF-CVE-2026-96581.html) (fixed in 3.37.2)
  and [EEF-CVE-2026-114214](https://cna.erlef.org/osv/EEF-CVE-2026-114214.html) (fixed in
  3.37.1).
- **AshPostgres security floor raised to `~> 2.15 and >= 2.15.2`** for
  [EEF-CVE-2026-115627](https://cna.erlef.org/osv/EEF-CVE-2026-115627.html) and
  [EEF-CVE-2026-115635](https://cna.erlef.org/osv/EEF-CVE-2026-115635.html); 2.14.5 is
  retired. The AshSql floor moves to `~> 0.8 and >= 0.8.4`, the minimum AshPostgres 2.15.2
  requires.
- Consumers locked below these floors must update them; see
  [Upgrading](documentation/topics/operations/upgrading.md). The development lock also moves Plug.Crypto to
  2.2.1 for [EEF-CVE-2026-105963](https://cna.erlef.org/osv/EEF-CVE-2026-105963.html).
  The DSL, public API, database schema, persisted response format, and token wire format
  are unchanged; no ash_onetime migration is required.

## v1.6.0 — October 10, 2026

- Add optional nonce `retain_for`: integer seconds for `Transaction.nonce/2`, or a
  `{count, unit}` duration in the resource DSL `window`. Acceptance still uses `max_age`;
  stored claim retention uses `retain_for` plus skew and the existing cleanup margin.
  Omission preserves 1.5.0 behavior. Values below `max_age` or beyond the duration bound
  are rejected at compile time and runtime.
- With extended retention configured, verified late replays of retained claims return
  `:nonce_already_used`; unclaimed expired proofs remain refused.
- Add `Transaction.nonce_retention_deadline/2` to read the stored deadline using the
  full transaction locator, without raw SQL or a required transaction.
- **Ash security floor raised to `>= 3.34.6 and < 4.0.0`** for
  [EEF-CVE-2026-101028](https://cna.erlef.org/osv/EEF-CVE-2026-101028.html), fixed in
  Ash 3.34.6. Consumers locked below 3.34.6 must update Ash to take 1.6.0.
- No migration is required. Existing rows keep their stored deadlines.

## v1.5.0 — October 7, 2026

Security dependency release. The package DSL, public API, database schema, persisted
response format, and token wire format are unchanged; no migration is required.

**Breaking dependency change:** consumers pinned below Ash 3.34.3 or Mint 1.10.2
must update those dependencies. See [Upgrading](documentation/topics/operations/upgrading.md) for the steps.

### Security

- **Ash floor raised to `>= 3.34.3 and < 4.0.0`.**
  [EEF-CVE-2026-94201](https://cna.erlef.org/osv/EEF-CVE-2026-94201.html) affects Ash
  `>= 3.5.1 and < 3.34.3` through unsafe atom-attribute filters that can exhaust the BEAM
  atom table. Ash 3.33.11 includes the
  [EEF-CVE-2026-93477](https://cna.erlef.org/osv/EEF-CVE-2026-93477.html) fix but remains
  affected by EEF-CVE-2026-94201, so 3.33.11 cannot be the package floor.
- **Optional Mint floor raised to `~> 1.10 and >= 1.10.2`.** Mint 1.10.2 backports the fixes
  for [EEF-CVE-2026-91043](https://cna.erlef.org/osv/EEF-CVE-2026-91043.html),
  [EEF-CVE-2026-92103](https://cna.erlef.org/osv/EEF-CVE-2026-92103.html), and
  [EEF-CVE-2026-94194](https://cna.erlef.org/osv/EEF-CVE-2026-94194.html). Mint remains
  optional and runtime-excluded; the requirement binds only dependency graphs that already
  carry the installer HTTP closure.
- **Security patches for existing feature lines:**
  [1.4.2](https://hex.pm/packages/ash_onetime/1.4.2) and
  [1.3.4](https://hex.pm/packages/ash_onetime/1.3.4) carry the same dependency floors.
  Applications staying on those lines can take the patch without adopting a newer
  feature line. Neither patch changes its line's DSL, API, schema, or wire format.

### Changed

- Result-handling examples preserve unhandled typed errors for the application’s handler;
  release checks exercise every documented code against all four introductory expressions.

- **Lock:** `ash` 3.33.11 → 3.34.4, `ash_postgres` 2.13.1 → 2.14.3,
  `ash_sql` 0.7.6 → 0.8.1, `spark` 2.7.3 → 2.7.6, `mint` 1.10.1 → 1.11.0, with
  `ex_ast` 0.16.0, `finch` 0.24.0, and `req` 0.7.5 riding the resolution, for the
  dependency-currency gate. The development lock exercises current releases while the
  published ranges retain the patched Ash 3.x and Mint 1.x compatibility lines.
- **Actual Livebook source execution is now a release gate.**
  `elixir scripts/check_livebooks.exs --local` evaluates every Elixir cell and persisted
  output in all three `.livemd` files against PostgreSQL before packaging; the
  `--published` mode repeats the same notebooks from the Hex dependency after publication.
  The existing `LivebookWalkthroughTest` remains a supplemental mirror test for selected
  idempotency and nonce shapes. The v0.1.1 entry below records the historical claim that this
  mirror regression-pinned the notebooks; it did not read or execute notebook source, and
  this release corrects that verification boundary.
- **Developer database setup follows the current repository policy.** The repository no
  longer ships `docker-compose.yml`; contributors point `.env` at PostgreSQL 18 and source
  it before the gate battery. macOS and Linux are the supported developer platforms;
  Windows developers use WSL2, and CI runs on Linux only. This current guidance supersedes
  the v1.3.1 historical repository description without rewriting that release record.

## v1.4.2 — October 6, 2026

- **Lock:** update AshPostgres from 2.14.2 to 2.14.3 after the dependency-currency
  gate identified the new patch release. Published dependency requirements are unchanged.
- **Documentation:** the getting-started, errors, and recipe examples preserve unhandled
  typed errors for the application’s handler instead of raising on an unlisted code.
  Release checks exercise every documented code against all four expressions, alongside
  the complete, safe HTTP mapping in the Phoenix guide.

## v1.4.1 — October 6, 2026

Security dependency-floor backport for the 1.4 line. There is no DSL, public API,
database schema, persisted response, token wire-format, or migration change.

- Raise the Ash requirement to `>= 3.34.3 and < 4.0.0`.
  [EEF-CVE-2026-94201](https://cna.erlef.org/osv/EEF-CVE-2026-94201.html)
  affects Ash `>= 3.5.1 and < 3.34.3`; 3.34.3 is the first release outside that range.
- Raise optional Mint to `~> 1.10 and >= 1.10.2`. Mint 1.10.2 backports
  [EEF-CVE-2026-91043](https://cna.erlef.org/osv/EEF-CVE-2026-91043.html),
  [EEF-CVE-2026-92103](https://cna.erlef.org/osv/EEF-CVE-2026-92103.html), and
  [EEF-CVE-2026-94194](https://cna.erlef.org/osv/EEF-CVE-2026-94194.html).
- Repair the three Livebooks to use explicit release requirements, real Ed25519 verification,
  and a real independently committed PostgreSQL receipt ledger. The 1.4 notebook behavior
  remains the behavior of that line; no later runtime feature is backfilled.
- Contributor setup uses macOS or Linux; Windows developers use WSL2. See
  [CONTRIBUTING.md](CONTRIBUTING.md) for the supported setup and executable gates.

## v1.4.0 — 2026-09-24

**Breaking behavior change (the reason this is a minor, not a patch):** a concurrent
same-key retry of an external-effect action that previously waited out the original and
replayed may now return `:request_in_progress` within the configured wait. Clients already
treat that code as wait-or-retry; consumers running check-then-act peers are the direct
beneficiaries.

### Added

- **Pre-peer claim lock for external effects (ADR-0010).** Before any peer call, the
  package takes the claim row `FOR UPDATE` in the caller's open transaction with a bounded
  wait — the new per-protection `external_lock_timeout_ms` option (default 2000,
  validated `1..25_000` — 5s of headroom under the committed-claim worker kill, requires
  `external_effect`). The same-key retry's committed-claim
  worker arms the same bound. A lock timeout maps to `:request_in_progress` (the local
  path's existing concurrent-retry semantic) and is terminal. The lock is
  generation-safe: it binds the claim id alongside the logical key, so a reaped-and-
  reinserted row fails closed (`:store_invariant`) instead of being adopted. Motivation,
  observed on live PostgreSQL: without the lock, an honest in-flight retry truthfully
  recovered `:absent` and executed under the same operation key while the original's
  execute was still in flight — and a check-then-act peer (conforming to the contract as
  published at v1.3.2) double-spends in exactly that window. With the lock, two executes
  under one key cannot overlap at the peer; dead-caller recovery is unchanged
  (`test/ash_onetime/external_contention_test.exs`, `test/ash_onetime/store/contention_test.exs`).
  The mutation battery pins the lock twice: `effect-lock-generation` (id bind defeated while
  kept, reds on generation adoption) and `pre-peer-lock-removed` (the lock call removed,
  reds on the unlocked race — B's red-proof). The `lock_timeout` GUC is scoped to the
  lock: captured before, restored after — it never caps the adapter's own writes.
  The internal AshOnetime.Store grows `lock_for_effect/3` and an options-taking `claim_committed/3`
  (the 2-arity facade is unchanged).

### Decisions (ADRs 0009-0011, each adversarially reviewed and judged)

- **ADR-0009 (Rejected): reap-surviving derived operation key.** A stateless derivation
  survives retention too — a post-retention retry would replay the prior generation's
  peer result instead of executing (a disclosed duplicate traded for an undisclosed
  no-op); a stateful one is correct only under an unknowable peer key-retention horizon;
  and the operation key is published callback API, so a derived key breaks every
  conforming adapter's claim join. The operator-side defense stays: business-level
  reconciliation before enabling the reaper on external-effect actions.
- **ADR-0011 (Rejected for wall-clock): library-side callback bounding.** The only
  in-package bounding mechanism (`timed_callback/4`'s Task) runs the callback outside the
  caller's transaction, silently breaking transactional adapter writes. The DB-resource
  bound (opt-in `idle_in_transaction_session_timeout`) and a configurable immediate
  post-ambiguous `recover/3` are recorded as candidates with named decision criteria.

### Documentation

- **External-effect contract corrected** (design review 2026-09-24):
  - ADR 0001's claim that a duplicate side effect requires BOTH a lying adapter AND a
    failing peer is corrected by a dated amendment: an honest in-flight retry alone
    produced concurrent same-key executes (now prevented by the lock; the peer-side
    residue — a sequential lying `:absent` — keeps key idempotency a MUST, with atomic
    key claims a SHOULD).
  - The adapter execution environment is normative: both effect callbacks run inside the
    caller's open PostgreSQL transaction (observed per callback, including the caller's
    backend `idle in transaction` on `pg_stat_activity`) and the package applies no
    timeout to them; adapters MUST bound their own peer call, and an ambiguous execute is
    followed by recover in the same transaction (up to two adapter timeouts of hold).
  - Reaping an external-effect claim documented honestly: the operation key is the claim
    UUID, so a post-reap retry runs under a new key and no key-based defense remains at
    either layer (external-effects guide, operations guide, ADR 0002 amendment).
  - New `:absent` vs `:unknown` mapping table for real HTTP peers (the
    404-under-replica-lag double-spend trap) plus a worked bounded HTTP adapter in the
    external-effects guide.
  - New Recipe 4 — external effect via a transactional outbox (the outbox row as the
    ExternalEffect peer, keyed by the operation key, committing with the action), including
    the acceptance-receipt classifier rule, the race-absorbing `on_conflict` key claim, and
    the receiver-side cross-generation deduplication boundary.
  - `:request_in_progress` documented on the external path; the previously unlisted
    `:worker_timeout` added to the error table.

## v1.3.4 — October 6, 2026

- **Documentation:** result-handling examples preserve unhandled typed errors for the
  application’s error handler. The release checks exercise every documented code against all four examples;
  the shared HTTP mapper produces safe public responses.

Security dependency-floor backport for the 1.3 line. There is no DSL, public API,
database schema, persisted response, token wire-format, or migration change.

- Raise the Ash requirement to `>= 3.34.3 and < 4.0.0`.
  [EEF-CVE-2026-94201](https://cna.erlef.org/osv/EEF-CVE-2026-94201.html)
  affects Ash `>= 3.5.1 and < 3.34.3`; 3.34.3 is the first release outside that range.
- Raise optional Mint to `~> 1.10 and >= 1.10.2`. Mint 1.10.2 backports
  [EEF-CVE-2026-91043](https://cna.erlef.org/osv/EEF-CVE-2026-91043.html),
  [EEF-CVE-2026-92103](https://cna.erlef.org/osv/EEF-CVE-2026-92103.html), and
  [EEF-CVE-2026-94194](https://cna.erlef.org/osv/EEF-CVE-2026-94194.html).
- Repair the three Livebooks to use explicit release requirements, real Ed25519 verification,
  and a real independently committed PostgreSQL receipt ledger. The 1.3 notebook behavior
  remains the behavior of that line; no later runtime feature is backfilled.
- Contributor setup uses macOS or Linux; Windows developers use WSL2. See
  [CONTRIBUTING.md](CONTRIBUTING.md) for the supported setup and executable gates.

## v1.3.3 — tagged, never published

The `v1.3.3` tag was created on October 6, 2026, but 1.3.3 was never published to Hex.
Version tags are never moved or deleted, so the tag stays and 1.3.4 is the next published
release.

## v1.3.2 — 2026-09-20

### Security

- **Optional Mint floor raised to `~> 1.10 and >= 1.10.1`** following ADR 0004:
  `mix hex.audit` flagged EEF-CVE-2026-82672 against the locked 1.10.0 — an
  unvalidated chunk-size line tail in Mint's HTTP/1 client enabled response
  smuggling against strict intermediaries on pooled connections. 1.10.1
  (2026-09-19) carries the fix. Mint stays `optional: true` and
  runtime-excluded: the floor binds only hosts that already carry the
  installer closure, and no core consumer pulls it. The package check,
  optional-integration matrix, and dependency-security tripwires move
  together. OBSERVED: `mix hex.audit` clean after the raise.

- **Lock:** `ash` 3.33.4 → 3.33.8 and `ash_sql` 0.7.5 → 0.7.6, riding the
  dependency-currency gate (resolver-updatable drift). The published non-Mint floors
  are unchanged — `>= 3.33.4 and < 4.0.0` for Ash remains the CVE-derived
  minimum; `mix hex.audit` reports no advisories against the new lock.

### Added

- **`AshOnetime.Verified.new/1`** — the sanctioned constructor for the opaque
  `Verified` type. `t` stays opaque — a Dialyzer-enforced construction
  convention: consumer code that builds the struct literal violates the
  opacity contract (`contract_with_opaque`, OBSERVED at 1.2.3 in a consumer
  sweep; suppressed there pending this release). Opacity is not the runtime
  anti-forgery boundary — that remains the admission path (DSL-configured
  verifier/minter callbacks under a bounded context, reserved-input
  rejection). `new/1` validates at mint time what every internal consumer
  holds a `Verified` to: `key` and `verifier_id` non-empty binaries
  (`verifier_id` at most 128 bytes), `issued_at` and the optional `expires_at`
  well-formed DateTimes with `expires_at` at or after `issued_at`; unknown,
  duplicate, and missing keys are rejected, and the constructor never raises.
  Purely additive: no existing export changed (the export census grew
  `new: 1`), the Elixir requirement and non-Mint dependency floors are unchanged. The
  nonce livebook, its walkthrough mirror, and the transaction-owned admission
  guide now demonstrate the constructor; CI gained a test-env dialyzer leg so
  the consumer-shaped opacity fixture stays analyzed.

## v1.3.1 — 2026-09-17

No consumer-facing changes: the published Elixir requirement (`~> 1.20`), every
dependency floor, and the public API are identical to v1.3.0. This release hardens
how the project itself builds and verifies — on every platform it supports.

### Changed

- **Toolchain identity is enforced in-repo, before anything compiles.** The Elixir
  support window stays `~> 1.20`; `config/config.exs` now refuses any Erlang/OTP
  build outside the supported set (`28`, `29`). `System.version/0` does not encode
  the OTP build, so a same-Elixir foreign build previously compiled silently and
  poisoned shared `_build`/PLT state. The guard never ships — `config/` is excluded
  from the package — and its set grows only in the same commit that adds a CI leg:
  a dedicated `otp-28` CI job now proves the 28 end, while `.tool-versions`
  (Elixir 1.20.4 on OTP 29.0.3) and the primary CI runtime hold the 29 end.
- **macOS/Linux/Windows capability is a hard requirement, not a preference.** Every
  POSIX-only tool in the developer surface is gone: the dependency-currency gate
  moved from a bash script to `scripts/check_deps_currency.exs` (same exit-code
  contract; all four outcomes proven — green, resolvable drift, deliberate pin,
  unparsable table), every `System.cmd("mix", ...)` call site in tests and battery
  scripts spawns through `AshOnetime.Portable` (`cmd /c` wrapping for Windows'
  .cmd shims), and `.gitattributes` (`* text=auto eol=lf`) keeps a Windows checkout
  byte-exact for `mix format --check-formatted`. CI proves the weakest platform
  continuously: a `windows-build` lane (clone, deps, format, compile, audits,
  credo, currency gate, hex.build) and a `windows-db-battery` lane that installs
  PostgreSQL 18 natively via chocolatey (service containers are a Linux-only
  feature) and runs the full `mix test`. The heavier release gates (mutation
  battery, unpacked-package check, optional-integration matrix) remain
  ubuntu-proven and are named as such in the workflow.
- **Test database substrate:** `docker compose up -d` provisions the exact
  PostgreSQL 18 the harness requires, with the host port taken from `.env`
  (`PGPORT`, default 18841 — the same port CI pins) so the dedicated instance
  never collides with another local listener; `.env.example` documents the
  `PG*` variables, the fail-closed `DATABASE_URL`, and `HEX_API_KEY`. The harness
  still fails closed — on the dedicated shape rather than one string: ecto
  scheme, `postgres` user, loopback host, `ash_onetime_test` name, any port
  except the shared default 5432.
- **Dependency currency is mechanical:** `scripts/check_deps_currency.exs` exits
  nonzero on resolver-updatable drift (`mix hex.outdated` "Update possible") and
  prints blocked packages with the requirement chains holding them. OBSERVED:
  dialyxir 1.4.7 → 1.4.8, ex_doc 0.40.3 → 0.40.4, and oban 2.23.1 → 2.24.1 moved
  to latest; `mix hex.audit` reported "No retired or security advisory packages
  found" before and after the move.

## v1.3.0 — 2026-09-16

### Security

- **Breaking dependency change:** raise the consumer floors to Ash 3.33.4,
  AshPostgres `~> 2.13`, AshSql 0.7.1, Igniter 0.8.4, and Mint 1.10.0, following
  ADR 0004. OBSERVED: `mix hex.audit` on September 15, 2026 reported 26
  advisories against the previous lock; the OSV ranges and Hex release metadata
  identify these patched minimums. EEF-CVE-2026-86338 (published September 16,
  fixed only in Ash 3.33.4) moved the Ash floor above the initial 3.33.0 choice
  before release — CI's floor-cell audit caught it. The doctor, CI floor, and
  package check move
  together. Mint is optional and excluded from this package's runtime application
  list; existing optional integrations retain their startup boundaries. **Ash 3.33
  additionally requires the consumer config `config :ash, default_string_length_count:
  :codepoints` (or `:mixed`)** — without it an application's own resources fail to
  compile; see the upgrading guide for the full consumer steps, including this one.
- **Lock:** `ash` 3.32.0 → 3.33.4, `ash_postgres` 2.11.0 → 2.13.1,
  `ash_sql` 0.6.6 → 0.7.5, `igniter` 0.8.3 → 0.8.4, `mint` 1.9.3 → 1.10.0, with
  `req` 0.7.4, `spark` 2.7.3, and `spitfire` 0.4.1 riding the resolution.

### Changed

- **Test harness:** Ash 3.33's mandatory string-length counting mode is set to the
  recommended `:codepoints` (`config/config.exs`), and the compile-fixture
  subprocess runners start Mix and mirror the mode (the fresh VMs read no config).
  The dynamic-repo transaction test's readiness receives and the test pool's
  checkout queue were widened to bounded patient windows — the default 100ms/6s
  ceilings flaked under scheduler and host load; no fail-closed semantics changed.
  The optional-integration matrix script now also observes the resolved Igniter
  and Mint versions against the security floors, gains conflict proofs (exact
  advised pins must fail to resolve), and joins the release-gate battery.

## v1.2.3 — 2026-08-27

### Changed

- **Runtime application closure of the package's `.app` spec** — `plug`, `oban`,
  `igniter`, and `stream_data` now carry `runtime: false`, so none of them appear in
  the generated `applications` list anymore. Before this release, every host that
  carried one of the optional integrations in its own dependency closure inherited
  it as a runtime application of ash_onetime (the extension's app spec claimed its
  boot and release closure), and every host inherited `stream_data` unconditionally.
  The opt-in contract is unchanged: the Plug module, the Oban workers, and the
  Igniter installer compile exactly when the host itself lists the dependency
  (the optional-dependency matrix passes unchanged), and the published Hex
  requirements still mark the three integrations `optional: true`. `stream_data`
  remains a published requirement because Ash itself requires it transitively in
  every environment — Mix rejects an `only: :test` restriction alongside Ash's
  unrestricted entry — but it no longer contributes to this package's runtime
  applications. Dev-side, the dialyzer PLT now names `:oban`, `:plug`, and
  `:igniter` explicitly, since `runtime: false` deps are no longer seeded into the
  PLT automatically while the guarded integration modules still analyze against
  them.

## v1.2.2 — 2026-08-25

### Added

- **`AshOnetime.Transaction.claim_id/1`** — the one sanctioned accessor for a
  fresh admission's claim UUID (`Admission` stays opaque by contract). The
  UUID is the durable address of the claim inside the store: persisting it
  lets a host correlate its own invocation records with the claim and hand
  the unchanged UUID to an external execute/recover peer. A pure read (no
  process/transaction/store interaction); test-pinned against the stored
  claim row, and the architecture export inventory is updated.

## v1.2.1 — 2026-08-22

### Changed

- **README**: a mutation-battery badge (130 sentinels, each proven RED under its own
  mutation before it is trusted) and an explicit test-assurance statement — every
  library module at 100% line coverage, with the mutation battery as the assurance
  bar. Documentation only; no code, DSL, or contract change.

## v1.2.0 — 2026-08-22

Additive operations-preflight and hardening release. No breaking change, no DSL/contract
change, no migration.

### Added

- **`mix ash_onetime.doctor --live`** — opt-in schema-currency preflight: connects to the
  database read-only and fails when the installed schema is not current for the running
  package (missing `logical_partition` columns, response-payloads table or its `_default`
  partition, cleanup/reap functions by exact arity, or delete-guard triggers) — the
  upgrade-without-migrating failure mode, caught at preflight instead of at the first
  admission after deploy.
- **Backup/restore runbook** (`documentation/operations.md`) — the `restore-from-backup`
  procedure: per-strategy exposure of a rewound admission store (bounded nonce windows,
  fresh re-execution of post-restore-point idempotent effects), reconciliation scoping,
  and the post-restore partition roll-forward.
- **PostgreSQL floor documentation** (README, operations.md) — the SQL surface requires
  PostgreSQL 11+ (declarative hash/range partitioning with default partitions,
  `SKIP LOCKED`, `pg_advisory_xact_lock(bigint)`); CI exercises PostgreSQL 18 and versions
  below it are unverified.

### Fixed

- **Store digest comparisons unified to constant-time** — the last two plain-`==` digest
  comparisons in the store (the stored-payload digest check on replay load and the
  caller-digest check at completion) now use a size-guarded `:crypto.hash_equals` helper,
  one convention for every digest comparison site in the library. No behavior change:
  neither site compares attacker-secret material, and both operands were already
  32-byte-constrained.
- **Test suite**: the `RollContentionTest` full-suite flake (~10%/run) is eliminated at
  the mechanism — `Sandbox.start_owner!/2`'s asynchronous teardown could leave the
  caller's ownership allowance in place long enough for a back-to-back second owner in
  the same process to crash with `{:already, :allowed}`. Same-process sequential owner
  sites now use an in-process `checkout`/`checkin` helper
  (`AshOnetime.Test.RealConnection`), with a 100-cycle tripwire pinning the class; the
  timing-dependent telemetry-flush and ETS-TTL sleeps are deterministic. No library code
  changed.
- **Test suite**: direct unit coverage for the admission decision functions — every
  `resolve/5` arm (all `execution_class/2` mappings, transaction-mode/locator/identity/
  claim-state invariant rejects, `:complete` replay and fingerprint mismatch,
  `:processing` per mode, `:collision` match/malformed, the exact-shape
  `:execute_untracked` escape with a fail-closed test per guard dimension, the
  `store_error` fallthrough) plus the request/claim sanitizers, exposed as `@doc false`
  test seams and pinned by the architecture census. The dev-build seam-absence tripwire
  was also de-vacuated: its subprocess probe now loads the module before
  `function_exported?/3` (an unloaded module probes false unconditionally).

## v1.1.0 — 2026-08-20

Additive transaction-owned admission for applications whose effect boundary is an existing
Ecto transaction rather than an Ash action.

### Added

- **`AshOnetime.Transaction`** — public `idempotency/2`, `nonce/2`, and `complete/2`
  operations that require an existing PostgreSQL `READ COMMITTED` transaction and never start
  or commit one. Idempotency replays exact response bytes; nonce collisions reject; typed errors
  and all claims remain bound to the caller transaction.
- **Logical partitions** — a bounded UTF-8 authority component included in every claim,
  collision identity, response payload locator, cleanup path, and cache key. Identical
  operation/scope/key triples in distinct partitions are independent without importing a host
  application's tenant types.
- **`mix ash_onetime.gen.logical_partitions`** — reversible upgrade migration for 1.0 installs.
  Existing rows backfill to `global`; rollback refuses while non-global authority exists.

### Compatibility

- Existing Ash resource protections continue in the `global` logical partition and retain
  their existing public behavior.
- Fresh generated installs include logical partitions. Existing installs run the new upgrade
  task once before admitting non-global transaction-owned work.

### Documentation

- Updated Getting Started, Upgrading, README status, and every runnable Livebook to select the
  `1.1` package line. All three notebooks now link the transaction-owned admission guide, and a
  documentation-currency tripwire keeps their install requirements aligned with `mix.exs`.

## v1.0.0 — 2026-08-19

The 1.0 stability release: the surface contract is frozen (published in full in
[upgrading.md](documentation/topics/operations/upgrading.md) — docs are the contract; breaking changes to
the documented surface now happen only at 2.0, with reserved break-rights for security,
behavior-correcting bug fixes, and new compiler/linter warnings). Pre-1.0 (0.x) releases
were explicitly non-binding; 1.0.0 is the compatibility baseline. The persisted response
format (ADR-0007) and the token wire format (ADR-0008, window-bounded) are frozen
compatibility surfaces.

### Fixed

- **Ash requirement pin validation** (release tooling): `ASH_ONETIME_ASH_VERSION` is now
  compile-time validated — it must parse as a version AND lie within the published
  requirement range; pre-release and build suffixes are rejected; a release exported with
  the variable unset is asserted by the package gate to carry the floating requirement in
  the archive metadata.
- **Telemetry contract** (`AshOnetime.Telemetry`): the default `attach/0` router now
  covers the full closed surface — all 13 events including the `:uncertain_exception`
  diagnosis event (previously silently dropped); the moduledoc was rewritten to the router
  reality (the phantom `metrics/0` reference is gone); the diagnosis event's closed
  atoms-only metadata shape (`%{strategy, phase, exception}`) is validated before
  emission.
- **Admission test seam**: the Process-dictionary test-store redirect in the internal
  Admission module is no longer compiled under `Mix.env() == :test` — it is gated on
  `Application.compile_env(:ash_onetime, :allow_admission_override, false)`, default-off
  in every build environment (mirroring the token verify-clock gate). A consumer building
  deps with `MIX_ENV=test` no longer ships the redirect; calling the seam without the
  explicit opt-in now raises a named error.

### Documentation

- ADR-0008 records the token wire-format compatibility rule (window-bounded: a 1.x
  reader verifies tokens minted by any earlier 1.x writer while inside their acceptance
  window; no permanent freeze) alongside the persisted response-format rules (ADR-0007).
- The operations runbooks' diagnostics are all executable (each snippet verified against
  a live database): the vacuous default-partition count became a stranded-row count, the
  non-runnable IEx backlog snippet was replaced by its SQL path, and the pool diagnostic
  is a checkout-queue watch on the repo query event.
- Worker-backoff records corrected (ADR-0005 and every prose carrier): Oban's default is
  ~36–40 s at three attempts, not hours; the custom backoff's rationale is re-derived
  honestly (spaced DDL-class retries, wide jitter, 120 s cap).
- ADR batch: ADR-0001 (external-recovery `:absent` trust boundary), ADR-0003 (live
  committed-claim failure taxonomy), ADR-0004 (forward-compatible floor posture) amended;
  ADR-0006 (point-events observability) and ADR-0007 (persisted response-format
  compatibility for 1.x) added.
- SECURITY.md publishes the support and disclosure policy (supported-versions table,
  7-day ack / weekly updates / coordinated disclosure); CI battery claims name the
  per-cell battery precisely; the ROADMAP is reconciled (portable status column, all
  eleven rows verified).

## v0.7.0 — 2026-08-18

Security release: raises the Ash floor to 3.31.3 after EEF-CVE-2026-67579. **Breaking
dependency change** — consumers on Ash 3.29.3–3.31.2 must bump Ash to ≥ 3.31.3 (the
library is pre-1.0, so the minor version carries the break per the documented convention).

- **Ash floor raised to 3.31.3** (from 3.31.1). EEF-CVE-2026-67579 (filter expression
  injection via a forged keyset pagination cursor — HIGH, CVSS 7.5, unauthenticated, no
  application-side workaround) affects Ash below 3.31.3 and is fixed only in 3.31.3; Hex
  additionally retired 3.31.1. The published `>= 3.31.1` requirement let consumers resolve
  a retired or advised Ash, and `mix hex.audit` — a required gate — failed on the 3.31.2
  lock. The floor was derived from the complete OSV advisory inventory for hex `ash`
  (11 advisories; maximum fixed-version 3.31.3; 3.31.3 not retired), not from the absence
  of a Hex label. See ADR-0004 (Security-driven Ash floor, amended). The CI matrix moves
  from `[3.31.1, latest]` to `[3.31.3, latest]` — transiently both cells resolve to 3.31.3
  until the next Ash release.
- **Doctor floor guard directly tested:** the doctor's Ash-floor verdict is extracted as a
  pure `floor_status/1` seam with reject tests for the retired 3.31.1 and the advised
  3.31.2 (red-proven before the floor bump), plus a mutation-battery entry
  (`doctor-ash-floor`) that re-proves the guard red-capable on every release run. The Oban
  queue advisory verdict is likewise a pure seam (`oban_queue_status/2`) with both arms —
  Oban loaded and not loaded — covered. Doctor output is unchanged; the three strict-Credo
  findings that red-barred the latest-Ash CI cell are fixed.
- **Lock:** `ash` 3.31.2 → 3.31.3 (with `ecto` 3.14.2 and `reactor` 1.0.6 riding the
  resolution).

## v0.6.0 — 2026-08-10

Minor bump: two additive enhancements (new Mix task + Phoenix guide) plus internal
perf/cleanliness gap closures. No breaking change, no consumer upgrade action.

- **`mix ash_onetime.doctor`** — a read-only upgrade-preflight that checks the Ash security
  floor (fatal if below 3.31.1), Oban queue configuration (advisory — warns on a missing
  `:ash_onetime_partitions` queue that strands the retention-safety path), and prefix validity.
  Mirrors the runtime Mix task family; run after install and on each upgrade.
- **Phoenix integration guide** (`documentation/phoenix.md`) — a runnable Phoenix controller
  recipe wiring the Plug, the `replayed?/1` → 200/201 + `Idempotent-Replayed` header signal,
  and the error-code → HTTP-status mapping into a complete controller pattern. Closes the gap
  where every existing recipe stopped at plain Elixir tuples.
- **Cleanup delete-guard probe partition-scoped** — the `:complete`-branch probe in the install
  migration now constrains `partition_date = OLD.response_partition` (the H1 read-path tail),
  turning an O(partitions) scan into a point lookup on every completed-claim delete. Same
  property shift as H1 (partition pruning vs cross-partition detection are mutually exclusive);
  the write path remains the authoritative guard.
- **Dead `trusted_context` parameter removed** from the internal scope/key resolution path
  (`admission.ex` `prepare_resolved`/`scope_hash`/`scope_component`/`key_hash`/`key_component`).
  No behavior change — the parameter was threaded but never read after M1's collapse.
- **L4 monitoring blind spot closed** — a stuck-`available` PartitionWorker query added to
  `operations.md` (the discard-alert watched `discarded` only; an unconfigured queue leaves jobs
  in `available` forever with no signal).

## v0.5.1 — 2026-08-10

Patch: test-only hardening. No consumer-visible change; no upgrade action required.

- **Invariant tripwire hardening (test-only):** the five test-coverage residuals the v0.5.0
  closeout accepted as documented gaps are closed. Each tripwire now observes the production
  function it claims to pin, and every one is proven RED-capable by mutation (mutate the
  production line, watch the test fail). The Oban worker error-tuple tests force a REAL
  `:lock_timeout` through database lock contention rather than reading source text. No
  production behavior change.
- **Internal test seams:** three pure helpers are now `@doc false` public callables so their
  contracts can be pinned directly — `Store.Postgres.roll_advisory_key/1`, `Cache.key/1`,
  `Resource.Verifier.verify_required_shape/2`. Undocumented, not a supported API.
- **Lint:** `mix credo --strict` now passes clean (implicit-`try` and `cond`→`if` refactors in
  the ETS cache adapter and the telemetry default handler — behavior-identical).
- **Dependency:** bumped `ash` from the retired `3.31.1` to `3.31.2` (within the existing
  `>= 3.31.1 and < 4.0.0` pin). 3.31.1 was retired upstream for a breaking bug.

## v0.5.0 — 2026-08-10

Minor bump: sixteen findings (M1–M5, L1–L11) from the v0.4.0 independent code review. Four
are CONSUMER-VISIBLE (read `documentation/upgrading.md` before upgrading); the rest are
internal hardening.

- **Independent code-review fixes (M1–M5, L1–L11):** sixteen findings from the v0.4.0
  independent code review, landed in four surface-cohesive clusters:
  - **M1 — bounded callback context:** verifier/mint/scope callbacks now receive exactly
    `%{resource:, action:}` (the prior code ran a dead `Map.take(trusted_context, [:keys,
    :now])` and threaded caller actor/tenant that no callback read; both dead paths removed).
    Least-privilege contract pinned by an admission test.
  - **M2 — reserved-input compile check now matches the runtime guard (CONSUMER-VISIBLE):** a protected
    resource declaring a reserved-named attribute (`:key`/`:issued_at`/...) with no accept
    now fails to compile (previously caught only at runtime by `reject_reserved/1`). Rename
    any such attribute (e.g. `:idempotency_key`).
  - **M3 — `@reserved` single-source:** the reserved-input list is now
    `AshOnetime.reserved_verification_inputs/0`, shared by the transformer (compile-time) and
    `Admission.reject_reserved/1` (runtime); the two copies can no longer drift.
  - **M4 — verifier defense-in-depth:** the Spark verifier now re-asserts strategy in
    `[:idempotency, :one_time_nonce]`, non-nil scope, non-nil key (mirroring the transformer),
    catching a transformer regression before runtime.
  - **M5 — clock override gate:** `@allow_test_clock_override` (`Mix.env() == :test`,
    deployment-fragile) replaced by `Application.compile_env(:ash_onetime,
    :allow_clock_override, false)` — the verify-side `:clock` override is off by default in
    every build; the test suite opts in via `config/test.exs`.
  - **L1 — constant-time comparator consolidated** onto `:crypto.hash_equals/2` (the
    hand-rolled XOR-reduce is gone); the `verify/3` rescue is documented as load-bearing for
    wrong-length signatures (`hash_equals/2` raises on unequal length — verified empirically).
  - **L2 — reap floor enforced at the guard:** `reap/3` rejects sub-86_400 callers with
    `:invalid_request` (no DB round-trip) instead of the migration's `22023` misclassified as
    `:store_invariant`.
  - **L3 — per-tenant advisory lock:** the partition-roll lock key is derived per-prefix, so
    distinct tenants roll concurrently (within-tenant serialization preserved). Cannot
    reintroduce a `CREATE PARTITION OF` race (per-schema partitions, distinct OIDs).
  - **L4 — dedicated `:ash_onetime_partitions` Oban queue (CONSUMER-VISIBLE):**
    `PartitionWorker` moves off the shared cleanup queue so forward partition creation
    (retention-safety) does not compete with routine cleanup under saturation. Operators must
    configure the queue. `documentation/operations.md` updated.
  - **L5 — worker error tuples carry the inner reason (CONSUMER-VISIBLE):** `{:error, :tag}` →
    `{:error, {:tag, reason}}` so the distinguishable store cause survives Oban exhaustion.
    Consumers pattern-matching the old bare atom must update to the 2-tuple inner shape.
  - **L6 — store-transaction exception telemetry:** `committed_claim_transaction` rescue
    emits `[:ash_onetime, :uncertain_exception]` with the exception class before collapsing
    to `:dispatched_unknown`. Telemetry-only posture preserved (no Logger).
  - **L7 — cache key length-prefix:** defense-in-depth framing for the cache key (today's
    fixed-32-byte components have no ambiguity; the framing future-proofs against a
    variable-length change).
  - **L8 — roll_forward OID scoping:** the `_default` partition OID subquery is now
    namespace-scoped (`pg_namespace`), matching the schema-scoped existence checks.
  - **L9 — change/generic_action dedup:** `dispatch_reservation`/`trusted_context`/
    `unavailable_error` hoisted to `Admission` (the near-verbatim duplicates removed).
  - **L10 — ensure_callbacks cycle diagnostic:** `Code.ensure_compiled` now distinguishes the
    `:unavailable`/`:module_unavailable` cycle case with clear ordering guidance.
  - **L11 — `prepare/3` spec dead arm removed** (the `Result.t()` arm never matched);
    dialyzer confirmed the downstream `store_error/1` was dead code and it was removed.

- **Replay read prunes to the claim's payload partition (H1):** the idempotency replay
  read path (`load_payload/2`) now constrains its `ash_onetime_response_payloads` query by
  `partition_date` as well as `claim_id`, turning a replay of a completed claim into a
  primary-key point lookup on the single monthly child partition instead of a scan of every
  monthly partition. The cost of a replay no longer grows with partition count (retention
  age). No behavior change on the authoritative path — the returned payload and the
  digest/partition-mismatch failure arms are unchanged. One incidental property changes: the
  read no longer detects a stray payload row in a *different* partition from the claim's
  authoritative one (this is necessarily dropped by partition pruning); cross-partition
  cardinality remains enforced at write time (`update_complete`) and re-asserted by the
  cleanup delete guard. ADR-0001 gains a read-path performance subsection. The production
  predicate is pinned by a registered mutation test; an EXPLAIN-based mechanism proof
  documents the pruning directly.

## v0.4.0 — 2026-08-09

Hardening, ops-readiness, and enhancement release. No breaking contract change for existing
consumers — the minor bump carries new public observability surfaces (the telemetry default
attach helper, the `:worker_timeout` result class, the ETS cache reference adapter) and the
span-events-out-of-scope decision. Existing consumers are unchanged; all new surfaces are
opt-in.

- **External-recovery adversarial-absence proof (H10):** a test proving the re-execution
  invariant against a lying-`:absent` adapter, plus a normative section in
  `documentation/external-effects.md` stating the adapter MUST prove absence and the peer
  MUST enforce idempotency by operation key. No runtime guard — the trust is inherent to the
  design (ADR-0001). The library's `:absent` trust is safe against a correct peer.
- **Worker timeout distinguished from disconnect (H11):** the committed-claim worker's 30s
  timeout now surfaces as a distinct `:worker_timeout` result_class on
  `[:ash_onetime, :store_uncertainty]`, separate from `:disconnected` and `:unknown`. All
  three fail closed; the distinction is operational triage (pool/lock contention vs network
  partition).
- **Oban worker backoff + discard alert (H20, ADR-0005):** the three maintenance workers
  (Cleanup, Partition, Reap) declare a bounded, jittered `backoff/1` (30–120 s) instead of
  the default exponential, so transient failures retry within the retention window. A
  documented discard-alert SQL names the operational signal for a stranded partition roll.
- **Telemetry default attach handler (H21):** `AshOnetime.Telemetry.attach/0` — an opt-in
  helper routing the closed event surface into a downstream `:metric` stream for a
  consumer's own aggregator. No `telemetry_metrics` dependency; the value-free invariant is
  preserved.
- **Telemetry span structure (H22):** documented that the library emits point events only
  (never span events), with the reason (`:telemetry.span/3` cannot preserve the value-free
  invariant — it force-injects `telemetry_span_context` and fires `:exception` inside the
  span before any caller rescue) and a recommended consumer-applied `:telemetry.span/3`
  wrapper.
- **Operations runbook (H23):** three named procedures (backlog-stuck,
  partition-discard-detected, pool-saturated) with exact SQL/telemetry queries.
- **ETS cache reference adapter (H30):** `AshOnetime.Cache.Ets` — bounded, TTL-aware,
  supervised, no third-party dependency. Makes the cache-degradation path reachable without
  a Redis dependency.
- **Admission unit tests (H31), key_source/claim property tests (H32):** direct test
  coverage for the pure decision functions and the security-boundary invariants (the
  suite grows from 500 to 553 tests).
- **Runtime security-surface docs (H33):** `@doc` on `token.ex`, `key_source.ex`,
  `fingerprint.ex`, `telemetry.ex` public functions.
- **CI-matrix-asserted compatibility documented (H34):** CONTRIBUTING names the CI matrix
  as the guard against transitive semantic drift (not the dep bounds).

## v0.3.0 — 2026-08-09

Security release: raises the Ash floor to the CVE-patched 3.31.1 and makes the architecture
census robust to dependency framework-injection drift. **Breaking dependency change** —
consumers on Ash 3.29.3–3.31.0 must bump Ash to ≥ 3.31.1 (the library is pre-1.0, so the
minor version carries the break per the documented convention).

- **Ash floor raised to 3.31.1** (from 3.29.3). EEF-CVE-2026-70395 (predicate injection in
  `manage_relationship` belongs_to lookup disclosing secret lookup keys) and
  EEF-CVE-2026-69659 (memory exhaustion via unbounded keyset-cursor deserialization) affect
  Ash below 3.31.1; both are patched in 3.31.1. `mix hex.audit` — a required gate — now fails
  on the 3.29.3 lock. Consumers pinned to Ash 3.29.3–3.31.0 must bump Ash to ≥ 3.31.1. See
  ADR-0004 (Security-driven Ash floor). The CI matrix narrows from
  `[3.29.3, 3.30.1, latest]` to `[3.31.1, latest]`.
- **Export census version-tolerance (test harness):** the documented public-export census no
  longer breaks on Splode/Ash framework-injection drift. It derives each module's
  project-authored exports from its own source AST, so framework-injected functions (e.g.
  Splode 0.3.2's `keyword_list_options?/0`) are auto-classified rather than hand-maintained,
  and the census guards exactly the project-owned public surface. This fixed a CI failure
  present since v0.1.0 across all Ash-matrix cells. Also fixes a seed-dependent flake in the
  ARCH-1 Splode-membership assertion (force-loads the module before the check).

## v0.2.0 — 2026-08-09

Feature release: the DPoP replay fence, forward response-partition maintenance (SEC-5/6), and
notebook-per-concern docs. New user-facing capabilities (minor bump); no contract break since
v0.1.1 — existing consumers are unchanged, all new surfaces are opt-in.

- **DPoP replay fence (admission):** add `commit: :independent` (default `:with_action`) on
  `:one_time_nonce` protections. When set, the nonce claim commits in its own transaction before
  the action body runs (via the existing `claim_committed` worker), so a body failure cannot make
  the proof reusable — RFC 9449 §11.1 request-attempt scope. A reused proof within the acceptance
  window is rejected with `:nonce_already_used` via the existing collision path. Opt-in: existing
  nonce consumers are byte-for-byte unchanged. Rejected (compile error) on `:idempotency`. No new
  table, migration, error code, or telemetry event. See ADR-0003 (Independent-commit nonce).
  Operational note: the `claim_committed`
  worker uses a +1 connection checkout per in-flight protected request and a 30s timeout (fails
  closed); size the pool accordingly.
- **SEC-5 (data-layer):** add forward monthly `response_payloads` partition creation
  (`Store.roll_partitions/2`, `mix ash_onetime.roll_partitions`,
  `AshOnetime.Oban.PartitionWorker`) plus a one-time forward migration
  (`mix ash_onetime.gen.roll_forward`). The install migration generates a fixed 13-month window;
  once retention exceeds it, payloads routed to `_default` and were never dropped (the drop path
  excludes `_default`), silently defeating bounded retention (ADR-0001:65 "reuse after retention
  is a new execution"). The roll keeps the window ahead of retention; the forward migration
  back-fills elapsed partitions, adds the index, and drains past-retention payloads stranded in
  `_default` via a claim-scoped delete. The roll is idempotent and concurrency-safe
  (advisory-locked, bounded `lock_timeout`). Existing installs run the forward migration once.
- **SEC-6 (data-layer):** add an index on `ash_onetime_idempotency_claims(response_partition)`.
  Cleanup's partition-empty check was a full scan per partition per cycle.
- Telemetry: add `:partitions_created` to the `[:ash_onetime, :cleanup]` event's result-class
  enum (closed-schema extension, pinned by a mutation fixture). See
  [Telemetry](documentation/topics/operations/telemetry.md).

## v0.1.1 — 2026-08-08

Adoption polish: a runnable Livebook walkthrough, richer Igniter installer, and adoption docs.
No contract change; safe minor bump from v0.1.0.

- Add runnable [Livebook notebooks](documentation/livebooks/idempotency.livemd) — one per
  concern (idempotency, one-time nonces, external recovery) — covering fresh execution, replay,
  fingerprint conflict, nonce spend/reuse, and the external-effect protocol end-to-end against a
  real PostgreSQL. Each notebook's code is regression-pinned by `test/ash_onetime/livebook_walkthrough_test.exs`.
- Extend the Igniter installer with a repeatable `--resource MyApp.MyResource` flag that wires
  `AshOnetime.Resource` into a resource and scaffolds a starter `onetime` block. Non-resource
  targets and missing modules are rejected loudly instead of silently no-op'ing.
- Add adoption docs: [Recipes](documentation/how-to/integration-recipes.md),
  [Telemetry](documentation/topics/operations/telemetry.md), [Upgrading](documentation/topics/operations/upgrading.md), and
  [FAQ](documentation/topics/about/faq.md). Add a README "When to use this vs. hand-rolled idempotency"
  section and a "Try it" livebook pointer.
- Reorder [Getting started](documentation/tutorials/get-started-with-ash-onetime.md) to lead with the consumer
  quickstart (install → protect → handle the result); move the test-DB harness to
  CONTRIBUTING. Fix the stale "not published yet" line (the package is live on Hex).

## v0.1.0 — 2026-08-08

- **Breaking (DSL):** collapse the dual `limits` surface into a single `protect`-level
  vocabulary. Response-size limits can no longer be declared on the `response` entity
  (`response ..., limits: [...]`); declare them on `protect` instead. The `protect limits:`
  option now accepts the full 11-key union vocabulary: `max_key_bytes`, `max_token_bytes`,
  `max_scope_components`, `max_fingerprint_bytes`, `verifier_timeout_ms`,
  `max_cache_entry_bytes` (key/verification/cache paths), and `max_response_bytes`,
  `max_response_depth`, `max_response_nodes`, `max_response_entries`,
  `max_response_scalar_bytes` (response payload). All keys are validated at compile time.
  To migrate, move any `response ..., limits: [max_response_*: ...]` keys onto
  `protect ..., limits: [...]`.
- Make `AshOnetime.Error` a Splode error of class `:invalid` so Ash recognizes it and
  preserves the typed `:code` through the action pipeline. Before, a protected-action
  failure was wrapped as `Ash.Error.Unknown.UnknownError` and the code (e.g.
  `:nonce_already_used`, `:key_reused_with_different_request`) was lost before it could
  reach the caller. Add `AshOnetime.Error.code/1` to recover the code from a leaf or class
  wrapper. See `documentation/errors.md` for the code→HTTP table.
- Add a caller-visible replayed-vs-fresh signal. After `Ash.create/2` / `Ash.run_action/2`
  returns, `AshOnetime.replayed?/1` reports whether the result was a stored replay (`true`),
  a fresh execution (`false`), or carries no signal (`nil` — untracked execution,
  primitive-return action, or unprotected). The signal rides `__metadata__[:ash_onetime]`
  for tracked admission classes; `:untracked` is deliberately not stamped to preserve
  untracked transparency. See `documentation/replay.md`.
- Broaden the Ash dependency requirement from `~> 3.29.0` (only 3.29.x) to
  `>= 3.29.3 and < 4.0.0`, so the package installs across the whole Ash 3.x line.
  The floor is 3.29.3, not 3.29.0: EEF-CVE-2026-55736 (private action arguments
  settable by user input) affects Ash 3.29.0–3.29.2 and is fixed in 3.29.3.
- Add a CI compatibility matrix (`.github/workflows/ci.yml`), configured to run
  the full gate battery — including `mix hex.audit` — against the 3.29.3 floor,
  each intermediate minor, and a floating `latest` Ash 3.x cell on every push
  and pull request once the repository is pushed to a GitHub remote.
- Establish the standalone Mix package, PostgreSQL 18 test harness, package boundary
  checks, accepted architecture decision, and project documentation.
- Add the per-action Spark resource DSL, normalized introspection, precompile rejection
  boundary, fail-closed runtime stubs, compile-fixture battery, and mutation proofs.
- Add PostgreSQL-authoritative idempotency and one-time nonce admission with exact operation,
  scope, key, fingerprint, transaction, and failure-direction invariants.
- Add transactional CRUD and generic-action execution, classified typed response persistence,
  digest-bound replay, and replay-safe lifecycle enforcement. The response contract digest binds
  the codec options, so stored bytes cannot be reinterpreted under changed options; replayed
  results carry the same `selected`/`tenant` metadata as a first execution.
- Enforce the configurable `max_scope_components`, `max_fingerprint_bytes`, and
  `max_response_bytes` limit overrides at their declared values, not only their package ceilings.
- Add bounded canonical encoding, HMAC-SHA-256 and Ed25519 signing, trusted verification facts,
  self-identifying tokens, and inclusive nonce windows.
- Add committed external-effect recovery points, stable peer operation keys, conservative
  ambiguous-outcome handling, and crash recovery.
- Add unpartitioned and operation-hash-partitioned claim layouts, date-partitioned response
  payloads, strict bounded cleanup, deletion guards, the prune task, and optional Oban cleanup.
- Add PostgreSQL-gated cache degradation, optional Plug header extraction, closed value-free
  telemetry, deterministic Igniter installation, and migration generation.
- Add system, architecture, mutation, documentation, exact Hex archive, unpacked consumer,
  and dependency audit release gates, run on the pinned Elixir 1.20.2 / Erlang/OTP 29 runtime.
