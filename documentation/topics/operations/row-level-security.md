<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Row-level security

Configure maintenance roles and policies for a claim store that uses PostgreSQL row-level
security. This guide also explains what a prune proves before dropping a payload partition.

## Partition emptiness

A consumer may put FORCE row-level security on the claims and payload tables, keyed per
tenant on `logical_partition`. Under FORCE RLS any count a non-owner runs can be narrowed
to the current tenant, so a partition holding other tenants' replay payloads could read
as empty. The prune establishes emptiness under the table owner.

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
(`check_enable_rls`). The probe sees every row or raises. If the partition is empty,
the routine drops it. On a live row or statement error, rollback to the savepoint
restores FORCE and reports that the partition was kept.

## Maintenance privileges

Per-schema SECURITY DEFINER functions run as the payload parent's owner. Runtime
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
in the recorded facts. See [Security](../security/security-model.md#maintenance-and-the-trusted-server).

Package tables stay in the selected table schema. Routines live in the owner-owned schema
`ash_onetime_` plus the first 48 lowercase hexadecimal characters of SHA-256 of the table
schema's UTF-8 name. The install record and status record both schema names, and the Store
resolves the actual table namespace before addressing its routine schema. Installation
revokes PUBLIC CREATE, grants USAGE to the maintenance role, and each step audits effective
CREATE under the trusted-owner/server boundary described in [Security](../security/security-model.md).
Publish package tables without row filters. A non-NULL publication row filter refuses the
step with `:untrusted_dependency`; publication membership without a filter is supported.

External completion arms the protection's `external_lock_timeout_ms` separately for its
payload INSERT and claims UPDATE, restoring the caller's previous `lock_timeout` after each
successful statement. SQLSTATE `55P03` returns `:request_in_progress` and rolls completion
back while retaining the committed processing claim for recovery.

Store SQL reserves 5,000 ms between the PostgreSQL statement timeout and the
effective Ecto timeout. A finite Repo or query timeout must exceed 5,000 ms.
A caller-owned transaction needs enough time for the Store call to finish. The
Store keeps any tighter PostgreSQL timeout already set by that caller.

Each maintenance step runs in a transaction with a separate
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
The reaper accepts 86,400 to 315,576,000,000 seconds. SQL rejects NULL or an out-of-range
horizon with SQLSTATE `22023`; the Store reports `:invalid_request`.
If an accepted horizon reaches before PostgreSQL's finite timestamp range, no finite
claim is old enough; the reap returns zero rather than raising a timestamp underflow.

Operational notes:

- **One lock budget per prune run.** `config :ash_onetime, :partition_prune_lock_timeout_ms, 2_000`
  (1 to 5,000 ms; invalid values return `:invalid_request`) bounds the whole call, including lock and trust preflight, not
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
  them. Each maintenance step owns and commits its transaction after the pass, and refuses nested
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
- **Children that already exist when you enable RLS must be brought in line once.**
  The copy runs at creation, not retroactively. Include this in the same migration that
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
- Keep the `_default` partition attached. A concurrent insert waits while the named
  partition drops, then routes to `_default`.
- **A DDL audit tool or event trigger that blocks `ALTER TABLE`** makes the prune keep
  every partition (reason `:ddl_blocked`) without failing cleanup. A hook reapplying FORCE
  similarly refuses with `:force_reapplied`.
