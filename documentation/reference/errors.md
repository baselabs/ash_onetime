<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Error codes and HTTP status

Use this reference to interpret errors from protected actions and select a safe HTTP
response. `AshOnetime.Error.code/1` reads the package code from a direct Splode leaf or
an Ash error class wrapper.

## Reading the code

`AshOnetime.Error.code/1` recovers the typed code from whatever Ash hands the caller,
without pattern-matching the wrapper shape:

```elixir
case Ash.create(changeset) do
  {:ok, record} -> record
  {:error, error} ->
    case AshOnetime.Error.code(error) do
      :nonce_already_used -> {:conflict, "nonce was already used"}
      :key_reused_with_different_request -> {:conflict, "key reused with a different request"}
      :request_in_progress -> {:conflict, "request is already processing"}
      :verification_failed -> {:unauthorized, "verification failed"}
      :verification_timeout -> {:service_unavailable, "verification timed out"}
# rule:errors-guide-error-fallback
      _code -> {:error, error}
    end
end
```

`code/1` returns `nil` when the error contains no `AshOnetime.Error` leaf.

This example handles common conflicts and verifier failures; other errors return unchanged
to your application's error handler. Use the [shared HTTP helper](../how-to/phoenix.md#share-one-sanitized-error-mapper)
to map every code in the tables below to a public response without exposing diagnostic
messages. An unlisted code must remain a handled error, never a missing `case` branch.

## Classes, categories and HTTP

Use `AshOnetime.Error.category/1` to group outcomes and `AshOnetime.Error.http_status/1`
to look up the status for a code. The Ash class controls how the framework wraps the
error. It can cover several statuses. Base retry decisions on the specific code
and the operation's contract.

Error codes are stable API. [ADR 0017](https://github.com/baselabs/ash_onetime/blob/011e2a81f0572c881c1aef59cee5fa4b07a3cabb/docs/adr/0017-error-catalog-and-categories.md)
records the catalog and its versioning rule.

| Code | Category | HTTP | Ash class | Meaning |
|---|---|---|---|---|
| `:admission_request_invalid` | `:failure` | 500 | `:framework` | The admission request is internally invalid. |
| `:admission_unavailable` | `:unavailable` | 503 | `:unknown` | Admission is unavailable (fail-closed; retryable). |
| `:algorithm_mismatch` | `:rejected` | 422 | `:forbidden` | A token algorithm does not match. |
| `:boundary_unavailable` | `:unavailable` | 503 | `:unknown` | The context boundary could not be read. Retry with the same logical key. |
| `:checkout_unavailable` | `:unavailable` | 503 | `:unknown` | No database connection could be checked out (pool exhausted or down). |
| `:claim_not_found` | `:rejected` | 404 | `:forbidden` | The claim has no recovery binding visible to the current actor and tenant. |
| `:clock_fault` | `:failure` | 500 | `:framework` | The trusted clock did not return a valid time. |
| `:context_changed` | `:conflict` | 409 | `:invalid` | The current persisted context differs from the context bound to this request. |
| `:corrupt_payload` | `:failure` | 500 | `:framework` | A persisted response payload failed its integrity check. |
| `:custody_contract_violation` | `:failure` | 500 | `:framework` | Custody raised, exited, was killed or returned a result outside its contract. |
| `:custody_timeout` | `:timeout` | 503 | `:unknown` | Custody exceeded its deadline; fail closed and retry only while the proof remains admissible. |
| `:custody_unavailable` | `:unavailable` | 503 | `:unknown` | The key holder is unavailable; verification fails closed. |
| `:disconnected` | `:unavailable` | 503 | `:unknown` | The database session was lost mid-operation: the connection dropped, or PostgreSQL reported a connection exception (SQLSTATE class `08`), a session termination (`25P03`, `57P05`) or a server shutdown or restart (`57P01`–`57P04`). Whether the statement committed is unknown. |
| `:dispatched_unknown` | `:unavailable` | 503 | `:unknown` | A statement was dispatched but its outcome is unknown, including SQLSTATE `40003` (statement completion unknown). Retryable. |
| `:duplicate_field` | `:invalid` | 422 | `:invalid` | A canonical map carried a duplicate field. |
| `:duplicate_map_key` | `:invalid` | 422 | `:invalid` | A canonical map carried a duplicate key. |
| `:executing_only_in_transaction` | `:rejected` | 422 | `:invalid` | `AshOnetime.deliver/2` requires a caller outside an open transaction. |
| `:executing_only_invalid` | `:failure` | 500 | `:framework` | The producer or external callback raised, threw, exited or returned values outside its contract. No value is delivered and local transactional work rolls back. An external peer may already have committed; reconcile through external recovery. |
| `:executing_only_lost` | `:failure` | 500 | `:framework` | The executing-only values cannot be delivered to this caller. Local transactional rollback undoes the local effect and claim, so a retry can execute and deliver a fresh value. An external peer may have committed before the local rollback; retry then recovers its existing effect with no value. An unavailable or uncertain completion read proves no absence: use external recovery to reconcile. A committed effect's lost value cannot be re-derived; revoke what it granted and reissue under a new key. |
| `:executing_only_refused` | `:rejected` | 422 | `:invalid` | `AshOnetime.deliver/2` refused an unsupported subject or execution path. |
| `:executing_only_requires_call` | `:rejected` | 422 | `:invalid` | An action that declares `executing_only` values requires `AshOnetime.deliver/2` as its entry point. |
| `:external_effect_unavailable` | `:unavailable` | 503 | `:unknown` | An external effect is unavailable. |
| `:external_recovery_unavailable` | `:unavailable` | 503 | `:unknown` | External recovery is unavailable. |
| `:fingerprint_too_large` | `:invalid` | 422 | `:invalid` | The request fingerprint exceeded its byte limit. |
| `:fingerprint_unavailable` | `:invalid` | 422 | `:invalid` | The request fingerprint could not be computed. |
| `:in_transaction` | `:failure` | 500 | `:framework` | Store maintenance was called inside a caller-owned transaction. It sends no SQL; invoke it outside that transaction. |
| `:install_mismatch` | `:failure` | 500 | `:framework` | The target differs from its declared install, a schema is already registered, or mandatory database objects are absent. |
| `:invalid_encoding` | `:invalid` | 422 | `:invalid` | A canonical encoding is invalid. |
| `:invalid_evaluated_at` | `:failure` | 500 | `:framework` | The trusted evaluation clock returned an invalid time. |
| `:invalid_expires_at` | `:invalid` | 422 | `:invalid` | A verified expiry is malformed. |
| `:invalid_issued_at` | `:failure` | 422 | `:invalid` | A token issuance timestamp is malformed. |
| `:invalid_key` | `:invalid` | 422 | `:invalid` | A key is structurally invalid. |
| `:invalid_key_id` | `:invalid` | 422 | `:invalid` | The token key identifier is malformed. |
| `:invalid_key_role` | `:invalid` | 422 | `:invalid` | A key source role is unrecognized. |
| `:invalid_message` | `:invalid` | 422 | `:invalid` | A signer message is invalid. |
| `:invalid_namespace` | `:invalid` | 422 | `:invalid` | The token namespace is malformed. |
| `:invalid_nonce_window` | `:rejected` | 422 | `:forbidden` | A well-formed nonce is outside its acceptance window, or its acceptance deadline is at or before the store's nonce cleanup bound. |
| `:invalid_option` | `:invalid` | 422 | `:invalid` | A DSL option is invalid. |
| `:invalid_options` | `:invalid` | 422 | `:invalid` | DSL options are invalid. |
| `:invalid_request` | `:failure` | 400 | `:invalid` | Request options or bounds are invalid. A maintenance budget must leave a positive server deadline. |
| `:invalid_signature` | `:rejected` | 422 | `:forbidden` | A token signature is invalid. |
| `:invalid_token` | `:invalid` | 422 | `:invalid` | A token is structurally invalid. |
| `:invalid_trust_boundary` | `:invalid` | 422 | `:invalid` | HMAC material did not prove same-service trust. |
| `:invalid_window` | `:rejected` | 422 | `:invalid` | The window configuration is malformed. |
| `:key_reused_with_different_request` | `:conflict` | 409 | `:invalid` | An idempotency key was reused with a different request fingerprint. |
| `:key_too_large` | `:invalid` | 422 | `:invalid` | A key component exceeded its byte limit. |
| `:key_unavailable` | `:invalid` | 422 | `:invalid` | A key component could not be resolved. |
| `:key_unusable` | `:rejected` | 422 | `:forbidden` | Custody could not use the selected key for this role. |
| `:limit_exceeded` | `:invalid` | 422 | `:invalid` | A configured limit was exceeded. |
| `:lock_timeout` | `:timeout` | 503 | `:unknown` | A row lock could not be acquired within the timeout. |
| `:lock_unavailable` | `:unavailable` | 503 | `:unknown` | A maintenance lock could not be acquired within the remaining lock budget. |
| `:maintenance_blinded` | `:failure` | 500 | `:framework` | Row security no longer satisfies the maintenance policy contract. |
| `:maintenance_not_installed` | `:failure` | 500 | `:framework` | The schema's maintenance status routine is missing. |
| `:maintenance_not_permitted` | `:failure` | 500 | `:framework` | The connecting role lacks the privileges required for maintenance or status. |
| `:maintenance_overdue` | `:unavailable` | 503 | `:unknown` | Maintenance is past its refusal deadline or partition coverage is below the admission floor. |
| `:maintenance_timeout` | `:timeout` | 503 | `:unknown` | SQLSTATE 57014 cancels a maintenance statement at its caller-armed deadline. Fixed message: "maintenance statement timed out"; details `%{}`. Transient; the step rolls back. |
| `:maintenance_undeclared` | `:unavailable` | 503 | `:unknown` | The target has no live maintenance registration. |
| `:maintenance_unverified` | `:unavailable` | 503 | `:unknown` | Maintenance status could not be verified before the cached verdict expired. |
| `:malformed_token` | `:invalid` | 422 | `:invalid` | A token envelope could not be parsed. |
| `:missing_option` | `:invalid` | 422 | `:invalid` | A required DSL option is missing. |
| `:missing_prefix` | `:failure` | 500 | `:framework` | The context-tenant schema prefix is missing or out of the 1..63-byte bound (fail-closed, not truncated). |
| `:namespace_mismatch` | `:rejected` | 422 | `:forbidden` | A token namespace does not match. |
| `:noncanonical_encoding` | `:invalid` | 422 | `:invalid` | A canonical encoding is non-canonical. |
| `:noncanonical_envelope` | `:invalid` | 422 | `:invalid` | A token envelope is non-canonical. |
| `:nonce_already_used` | `:conflict` | 409 | `:invalid` | A one-time nonce was already spent. |
| `:not_in_transaction` | `:failure` | 500 | `:framework` | Admission ran outside the required database transaction. |
| `:outcome_unknown` | `:unavailable` | 503 | `:unknown` | External recovery was ambiguous; the effect's outcome could not be determined (retryable). |
| `:outcome_unrecorded` | `:unavailable` | 503 | `:unknown` | A recorded effect outcome could not be confirmed. Reconcile using the same logical key. |
| `:outside_window` | `:rejected` | 422 | `:forbidden` | A well-formed proof is outside its acceptance window. |
| `:prefix_enumeration_failed` | `:failure` | 500 | `:framework` | The install's schema callback failed or returned invalid schema identifiers. |
| `:prune_blocked` | `:failure` | 500 | `:framework` | A direct `AshOnetime.Store.cleanup` call found a permanent prune refusal after its cleanup committed, or roll found FORCE row-level security reapplied to `_default` and rolled back. Scheduled maintenance reports prune refusals in the prune step's `refusals` instead. |
| `:recovery_context_invalid` | `:failure` | 500 | `:framework` | The trusted recovery context callback returned an invalid version or value. |
| `:replay_relationship_change` | `:failure` | 500 | `:framework` | A relationship change reached completion on a replay; the action's transaction was explicitly rolled back. |
| `:request_in_progress` | `:conflict` | 409 | `:invalid` | A `processing` claim is still in flight for this key — including, on external-effect actions, a same-key retry refused by the pre-peer claim lock within its configured wait (ADR-0010). |
| `:reserved_verification_input` | `:invalid` | 422 | `:invalid` | Reserved verification input was supplied. |
| `:response_classifier_failed` | `:failure` | 500 | `:framework` | The response classifier callback raised. |
| `:response_classifier_invalid` | `:failure` | 500 | `:framework` | The response classifier returned an invalid disposition. |
| `:response_codec_failed` | `:failure` | 500 | `:framework` | The response codec raised. |
| `:response_codec_invalid` | `:failure` | 500 | `:framework` | The response codec output is invalid. |
| `:response_codec_mismatch` | `:failure` | 422 | `:framework` | The persisted response codec does not match. |
| `:response_completion_failed` | `:failure` | 500 | `:framework` | Response completion failed. |
| `:response_contract_invalid` | `:failure` | 500 | `:framework` | The response contract is invalid. |
| `:response_contract_mismatch` | `:failure` | 422 | `:framework` | The persisted response contract does not match. |
| `:response_digest_mismatch` | `:failure` | 500 | `:framework` | The persisted response digest does not match the payload. |
| `:response_expired` | `:rejected` | 410 | `:invalid` | The matching claim remains authoritative, but its replay response has expired. No effect is dispatched. |
| `:response_fields_invalid` | `:failure` | 422 | `:framework` | The response field allowlist is invalid. |
| `:response_payload_invalid` | `:failure` | 500 | `:framework` | The persisted response payload is invalid. |
| `:response_persisted_state_invalid` | `:failure` | 500 | `:framework` | The persisted response state is invalid. |
| `:response_rejected` | `:rejected` | 422 | `:forbidden` | The response classifier rejected the result. |
| `:response_rollback` | `:rejected` | 422 | `:forbidden` | The response classifier requested a rollback. |
| `:response_value_invalid` | `:failure` | 422 | `:framework` | The response value is invalid. |
| `:scope_unavailable` | `:invalid` | 422 | `:invalid` | A scope component could not be resolved. |
| `:signing_failed` | `:failure` | 500 | `:framework` | A trusted signing operation failed. |
| `:store_failure` | `:unavailable` | 503 | `:unknown` | PostgreSQL rolled the statement back for a transient reason: a canceled statement (`57014`, for example the Store's statement deadline), a transaction rollback (class `40`: serialization failure, deadlock), insufficient resources (class `53`) or a system error (class `58`). Also the generic code for an unenumerated store reason. The store did not change. |
| `:store_invariant` | `:failure` | 500 | `:framework` | The database or an internal store request violated a contract. Correct the contract before retrying. |
| `:telemetry_invalid` | `:failure` | 500 | `:framework` | A telemetry event was invalid (internal). |
| `:token_too_large` | `:invalid` | 422 | `:invalid` | A token exceeded its byte limit. |
| `:unsupported_algorithm` | `:invalid` | 422 | `:invalid` | A token algorithm is not supported. |
| `:unsupported_isolation` | `:failure` | 500 | `:framework` | The connection's transaction isolation level is unsupported. |
| `:unsupported_term` | `:invalid` | 422 | `:invalid` | A canonical term is unsupported. |
| `:untrusted_dependency` | `:failure` | 500 | `:framework` | A package table or routine depends on untrusted database code. |
| `:verification_failed` | `:rejected` | 401 | `:forbidden` | A trusted verifier rejected the token. |
| `:verification_timeout` | `:timeout` | 503 | `:unknown` | A verifier or minter exceeded its deadline; fail closed and retry only while the proof remains admissible. |
| `:verifier_contract_violation` | `:failure` | 500 | `:framework` | A verifier or minter raised, exited, was killed or returned malformed facts. |
| `:worker_timeout` | `:timeout` | 503 | `:unknown` | The worker that commits an external-effect claim on its own connection did not finish within 30 seconds; it was stopped and whether its claim committed is unknown. The worker's transaction carries its own bound, so the Store's statement deadline does not cut it short. |

## `details` and classified data

The `details` map is part of the error struct and reaches sinks that serialize or inspect
the struct — `inspect(error)` in logs is the present-tense sink, and any future
AshJsonApi/AshGraphql integration renders struct fields into HTTP/API responses. (Note:
`Exception.message/1` and `Ash.Error.error_descriptions/1` render only the `message` field,
not `details` — but `details` is still on the struct and should be treated as
renderable-to-callers.) Never put key material, tokens, payloads, signatures, or PII in
`details`.

The library's own call sites populate `details` only with non-secret context — field or
option names (atoms) and numeric byte limits (e.g. `%{field: :key_id, maximum: 128}`).
Custody errors and allowlisted verifier/minter errors are rebuilt with fixed package
messages and empty details. Callback text, exception reasons and arbitrary returned terms
never become caller-visible diagnostics. Other explicit verifier/minter errors become
`:verification_failed`. Custody's closed error atoms map to `:invalid_signature`,
`:key_unusable`, `:custody_unavailable` or `:custody_timeout`; malformed returns and worker
failures become `:custody_contract_violation`.

`:replay_relationship_change` also uses a fixed message, "relationship changes cannot run
on a replay", and empty details. It rolls back explicitly even when the caller sets
`rollback_on_error?: false`.

The `:executing_only_*` codes use fixed messages and empty details. No executing-only value,
envelope or key ever reaches an error.

`outcome_unrecorded` is an external-recovery telemetry result, not a replacement for the
caller's typed recovery error. The independent outcome worker could not confirm its commit;
the external processing claim remains retained and a retry must recover it.
