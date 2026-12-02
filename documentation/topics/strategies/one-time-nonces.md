<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# One-time nonces

Use one-time nonce protection when a verified proof grants one use. A collision
returns `:nonce_already_used`. The claim stores proof admission without a response
payload.

Nonce keys must come from trusted local facts. A verifier checks untrusted action input and
returns `AshOnetime.Verified`; a minter creates the same trusted shape locally through
`AshOnetime.Verified.new/1`, the type's only sanctioned constructor (the type is opaque;
hosts never build the struct literal). The verified
key, issuance time, optional expiry, and verifier identity are used to derive the claim but
are sanitized out of retained admission state. Reserved action input names cannot bypass
that boundary.

The accepted issuance band is inclusive:

```text
evaluated_at - max_age - clock_skew <= issued_at <= evaluated_at + clock_skew
```

An explicit expiry is also inclusive through its skew allowance. Composite verified facts
validate each sibling's issuance and expiry; one invalid sibling rejects the whole claim.
The stored aggregate uses the latest issuance anchor and a digest of all verifier identities.

Nonce admission always uses authoritative PostgreSQL state and always fails closed when the
store is unavailable or uncertain. Caches are ignored. There is no configurable untracked
execution, response replay, or external-effect protocol in nonce mode.

## Retain claims longer than proof acceptance

Set `retain_for` to separate claim retention from `max_age`. This example accepts
proofs up to 300 seconds old and retains claims for 664 seconds.

<!-- nonce-retention-dsl:start -->
```elixir
protect :redeem do
  strategy :one_time_nonce
  scope [{:static, "redeem"}]
  key {:verified, :proof, MyApp.DPoPVerifier}
  window max_age: {5, :minute}, clock_skew: {0, :second}, retain_for: {664, :second}
end
```
<!-- nonce-retention-dsl:end -->

`retain_for` defaults to `max_age`. It must be at
least `max_age`; `retain_for + clock_skew` cannot exceed 2,147,483,647 seconds. Invalid DSL
values fail compilation; invalid transaction options return `:invalid_request`. An unclaimed
proof older than `max_age + clock_skew` still returns `:invalid_nonce_window`.

The retention deadline is `issued_at + retain_for + clock_skew + cleanup margin`;
composite proofs use the latest sibling deadline. The existing PostgreSQL safety floor
also keeps the deadline at least one cleanup margin after admission. Cleanup removes rows
only strictly after their stored deadline. Explicit token expiry still limits acceptance;
it does not shorten retention.

With `retain_for` explicitly configured, a verified late replay returns
`:nonce_already_used` while `now <= retain_until`, using the stored deadline. Past that
deadline it returns `:invalid_nonce_window`, even if cleanup has not removed the row.
Changing the presented retention policy cannot extend or shorten an existing deadline.
With no explicit `retain_for`, a late retry returns the window error. Verifiers still authenticate
proofs before admission and may reject them earlier (including `Token.verify/3`'s own
window checks).

An expired proof with explicit `retain_for` performs a read to classify the refusal:
its store result has `admission_dispatch: :sent`, including when no matching row exists.
Without `retain_for`, the window refusal remains `admission_dispatch: :not_started`.
Neither refusal admits the request or runs the protected effect. These dispatch fields
describe the admission attempt; the separate deadline reader always reports
`:not_started` on failure because it has no admission effect.

Transaction-owned callers pass integer seconds. Inside the caller's existing transaction,
with a trusted `verified_fact` and an authorized locator, the following also reads the
stored deadline. `repo` is the host repo, `prefix` its schema (or `nil`), and `clock` a
trusted module implementing `AshOnetime.Clock` (`AshOnetime.Clock` uses UTC time):

<!-- nonce-retention-transaction:start -->
```elixir
options = [
  operation: {MyApp.Gateway, :invoke},
  install: MyApp.Onetime,
  partition: tenant_id,
  scope: principal_id,
  key: nonce,
  prefix: prefix,
  verified: [verified_fact],
  max_age: 300,
  retain_for: 664,
  clock_skew: 0,
  clock: clock
]

:ok = AshOnetime.Transaction.nonce(repo, options)
locator = Keyword.take(options, [:operation, :partition, :scope, :key, :prefix])
{:ok, deadline} = AshOnetime.Transaction.nonce_retention_deadline(repo, locator)
deadline
```
<!-- nonce-retention-transaction:end -->

`nonce_retention_deadline/2` returns `{:ok, datetime}`, `:not_found`, or `{:error, error}`.
It can also run outside a transaction and observes the stored deadline without changing it.
It reads claims created by `Transaction.nonce/2` using that boundary's locator; it does not
translate resource DSL keys. The complete locator is a capability: the host must authorize
the caller's access to its partition, scope, key, operation, and schema before this call.
The library does not perform actor authorization. A read grants no admission. Inside a
transaction the query uses a savepoint, so a query error (such as an uninstalled schema)
does not abort the caller's transaction or discard its earlier writes.
No migration is required: nonce claims already store `retain_until`. Existing rows keep
their original deadlines; changing configuration affects newly admitted claims.

## Cleanup cannot reopen a spent proof

Each store keeps one nonce cleanup bound: the latest cutoff nonce cleanup has used.
Cleanup moves the bound to its cutoff before it deletes, in the same transaction, even
when nothing is eligible. Admission refuses a proof whose acceptance deadline,
`issued_at + max_age + clock_skew + cleanup margin`, is at or before the bound. Composite
proofs use the latest sibling deadline. It returns `:invalid_nonce_window`, or
`:nonce_already_used` while the proof's claim still exists.

Admission compares that deadline, not the stored `retain_until`. The stored deadline
follows the database clock, since it is at least one cleanup margin past the database
admission time. When that clock runs ahead of the clock that accepts proofs, or later
moves back, cleanup can remove a claim whose proof is still accepted. The bound keeps that
proof refused. Every removed claim kept at least the acceptance deadline, because
`retain_for` is at least `max_age`. A retry that presents a longer `retain_for` therefore
stays refused. The guarantee assumes an operation keeps its `max_age` and `clock_skew`;
widening either widens acceptance itself.

The bound passes the database clock only when an operator hands over a later cutoff or a
trusted replica removes an unexpired claim. Otherwise a fresh proof is refused only after
the database clock has passed its acceptance deadline.

Cleanup holds the bound's [advisory key](../operations/operations.md#advisory-lock-keys)
until it commits, and admission waits for it before reading the bound. A direct `DELETE`
of a nonce claim is refused unless its `retain_until` is at or before the bound. A trusted
replica delete, by a role that can `SET ROLE` to the owner with
`session_replication_role = replica`, first moves the bound to the claim's `retain_until`.
The nonce guard refuses any update to a claim outside such a trusted replica session, so a
stored deadline cannot be shortened to pass that check.

## DPoP replay fencing (`commit: :independent`)

By default a nonce spend commits **inside** the action's transaction, so an action-body
failure rolls the spend back. For
[RFC 9449 (DPoP)](https://datatracker.ietf.org/doc/html/rfc9449#section-11.1) §11.1 replay
protection, declare `commit: :independent` so the claim commits in its own transaction
**before** the action body runs (via the `claim_committed` worker). A body failure then
leaves the proof spent for the retention window, and a retry with the same proof is rejected
with `:nonce_already_used`:

```elixir
protect :redeem do
  strategy :one_time_nonce
  scope([{:static, "redeem"}])
  key({:verified, :proof, MyApp.DPoPVerifier})
  window(max_age: {5, :minute}, clock_skew: {30, :second})
  commit :independent
end
```

The worker commits on a separate PostgreSQL connection before the action runs.
The spend survives downstream failure. See the
[operations guide](../operations/operations.md#dpop-replay-fence-operational-characteristics)
for connection sizing and the worker timeout.

The default is `commit :with_action`. The `commit` option applies only to nonces.

## Verification callbacks

`AshOnetime.Token` provides bounded canonical envelopes for package-owned nonces. HMAC-SHA-256
requires explicit same-service trust. Ed25519 uses private signing material and public
verification material for separated trust. Verification requires the expected algorithm and
namespace outside the token, rejects noncanonical bytes, and performs meaningful signature
comparison. `Token.sign/3` and `Token.verify/3` take an `AshOnetime.KeyCustody` module
and pass `custody_context:` to that module. See [Tokens and key custody](tokens.md)
for Local material configuration and external holders. Provider-specific signature formats
belong in a verifier callback.

Custody, verifiers and minters run in supervised, unlinked workers, outside the caller's
process and transaction. The application default `callback_timeout_ms` is 5,000 ms, capped
at 30,000 ms; a protection can set `limits: [verifier_timeout_ms: n]`. A timeout kills the
worker and fails closed. Callbacks must obtain trusted configuration independently of the
caller's process dictionary. Verifier context contains only the resource and action.

A verifier wrapping `Token.verify/3` can return its error directly. The package preserves
`:invalid_signature`, `:key_unusable`, `:custody_unavailable`, `:custody_timeout`,
`:outside_window`, `:algorithm_mismatch` and `:namespace_mismatch`, rebuilding fixed messages
with empty details. Other explicit errors become `:verification_failed`; malformed facts,
raises, exits and killed workers become `:verifier_contract_violation` for both verifiers
and minters. A worker deadline becomes `:verification_timeout`.
