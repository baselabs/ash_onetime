<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Rules for working with AshOnetime

Use these rules when adding keyed protection to AshPostgres actions or using
`AshOnetime.Transaction`. Read the [Resource DSL](documentation/reference/resource-dsl.md)
for the declaration and [Compatibility](documentation/topics/security/compatibility-and-security-floors.md)
for supported dependencies.

## Installation

- Supervise an `AshOnetime.Install` for each Repo and schema set. Declare it in the
  resource's `onetime` section and pass it as `install:` to Transaction admission.
- Pass `--role-config OTP_APP:KEY` and, for optional status readers,
  `--status-role-config OTP_APP:KEY` to the migration generator. Use matching
  `{:config, otp_app, key}` references in the install. Populate the referenced settings
  from the deployment, for example from an application-prefixed `DATABASE_RUNTIME_ROLE`
  setting. Follow [Operations](documentation/topics/operations/operations.md#install-and-schedule-maintenance).

## Strategy and scope

- Declare one strategy per protected action. Use `:idempotency` for retries that return a
  stored result. Use `:one_time_nonce` when a captured proof must be refused on reuse.
- Declare a nonempty scope with all tenant and principal boundaries the action needs.
  Resolve missing scope data as an error. With attribute multitenancy, include the
  tenant attribute or a `{:tenant, module}` resolver. Context multitenancy already
  separates claim tables by schema.
- Let the library derive the operation identity from the resource and action.
- Bind the fingerprint to every argument and attribute that changes the effect.
  Treat a mismatched fingerprint as a conflict.

For an attribute-multitenant write with accepted `:account_id` and `:amount`:

```elixir
# Correct
scope [{:attribute, :account_id}]
fingerprint attributes: [:account_id, :amount]

# Incorrect: the scope drops the tenant and the fingerprint drops the amount.
scope [{:static, "charge"}]
fingerprint attributes: [:account_id]
```

## Admission and failure

- Use the protected resource's AshPostgres repository and transaction for local effects.
  Use [execute and recover](documentation/topics/admission/external-effects.md) for
  external effects on idempotent actions. Nonces only admit local effects.
- Let PostgreSQL decide admission. A response cache can supply payload bytes after
  authoritative admission.
- Refuse nonce admission whenever authoritative state is unavailable or uncertain.
  Idempotency can execute untracked only when admission was proved never dispatched
  and its protection explicitly enables `:execute_untracked`. An ambiguous call
  must fail closed.
- Keep cleanup behind the strategy's safe horizon. Preserve unresolved external
  processing claims and reconcile them with the authoritative peer.

## Verification and nonce retention

- Pass raw proofs to a trusted verifier. Mint trusted facts locally with
  `AshOnetime.Verified.new/1`. Keep verified keys, timestamps, algorithms, and state
  out of action input.
- Use HMAC only when signing and verification share a trust domain. Use Ed25519 or
  a provider-specific verifier when trust is separated. Keep application-specific
  signature formats inside the verifier.
- Set `max_age` for proof acceptance. Optional `retain_for` defaults to `max_age`,
  must be at least that long, and must keep `retain_for + clock_skew` at or below
  2,147,483,647 seconds. Use duration tuples in the DSL and seconds in
  `AshOnetime.Transaction.nonce/2`.
- Authorize the full locator before calling
  `AshOnetime.Transaction.nonce_retention_deadline/2`. Reading a deadline or retaining
  a spend grants no admission.

```elixir
# Correct: the action receives the raw proof.
key {:verified, :proof, MyApp.ProofVerifier}

# Incorrect: the nonce key would come from unverified input.
key {:client, :proof}
```

## Holds and maintenance

- Retain completed claims for open operations with a DSL `hold` module or
  `AshOnetime.Transaction.complete/3` with `hold: reference`. Use a reference unique
  within the logical partition.
- Release in the settling `READ COMMITTED` transaction using
  `AshOnetime.Transaction.release/2` or `AshOnetime.Changes.ReleaseHold`. The Ash
  change accepts `:reference`, optional `:resource`, and optional `:action`. Let
  the action resolve the target. Release obeys the caller's row security.
- Monitor unreleased holds with the live doctor and the held backlog. An unreleased
  hold keeps the claim and payload indefinitely.
- Apply the maintenance upgrade and call its routines through the declared
  maintenance role. Keep runtime roles separate from the owner and scope consumer
  policies to runtime roles. Prune requires an unfiltered emptiness check in a
  per-child subtransaction. See [Row-level security](documentation/topics/operations/row-level-security.md).

## Context boundaries

- Supply an explicit tenant on every boundary call. Store facts and resolve their
  advisory locks in that tenant.
- Use tag-anchored queries. Every matching fact must carry a named query tag so the
  lock set can cover the context. Keep reads and appends on the boundary API.
- On `:context_changed`, read the context again with `AshOnetime.Boundary.read/3`,
  reconsider the decision, and append using the fresh cutoff. At an HTTP boundary
  this is a 409 conflict.
- Use a counter row for hot numeric totals. Use a
  [context boundary](documentation/topics/admission/context-boundary.md) for
  conditional appends over facts spanning records.

## Result handling

- Read typed failures with `AshOnetime.Error.code/1`. Look up their category and
  HTTP status with `AshOnetime.Error.category/1` and `AshOnetime.Error.http_status/1`. Use the
  [HTTP status reference](documentation/reference/errors.md) to distinguish input,
  integrity, and transport faults. Preserve unrecognized errors for the application
  boundary and keep diagnostic details out of responses.
- Read `AshOnetime.replayed?/1` on the action result. Treat `true` as stored replay,
  `false` as tracked execution, and `nil` as an unavailable signal.
  See [Replay results](documentation/topics/strategies/replay.md).
