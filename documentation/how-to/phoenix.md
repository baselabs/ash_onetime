<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Phoenix integration

Use AshOnetime's optional Plug to capture request headers in a Phoenix application.
Pass the captured values to the same Ash actions and policies your application already
uses. This guide also shows how to classify errors at the HTTP boundary.

## Header capture

Add the Plug to the Phoenix pipeline before action dispatch. Check the
[compatibility page](../topics/security/compatibility-and-security-floors.md) for the
optional Plug requirement.

```elixir
pipeline :keyed_requests do
  plug AshOnetime.Plug,
    headers: [idempotency_key: "idempotency-key"],
    max_value_bytes: 255
end
```

The Plug writes present headers to `conn.private.ash_onetime.untrusted`. It expects
lowercase header names, accepts a single nonempty value per header, and raises
`Plug.BadRequestError` for duplicate, oversized, or invalid values. It leaves missing
headers out of the map. Require the header where the operation needs it.

Pass the raw idempotency key as an action argument. With AshJsonApi, keep resource routes
and policies in the Ash declarations. Use the application boundary's input mapping to
supply this argument before action dispatch.

```elixir
raw_headers = conn.private.ash_onetime.untrusted

changeset =
  Ash.Changeset.for_create(
    MyApp.Charge,
    :charge,
    %{account_id: account_id, amount: amount, idempotency_key: raw_headers[:idempotency_key]},
    actor: actor
  )
```

Here `actor` and `account_id` come from authenticated application context. For nonce
protection, map the raw proof to the argument in the `{:verified, argument, module}`
key source. Verification runs in the library from that declared callback.

## Share one sanitized error mapper

Read the typed package code with `AshOnetime.Error.code/1`. A transport may use the mapper
below to select a status and a recognized code string. Generate the JSON:API error
document through the application's error handling and keep diagnostic details there.
An unavailable result needs reconciliation before another effect can safely be attempted.

<!-- onetime-errors-helper:start -->
```elixir
defmodule MyAppWeb.OnetimeErrors do
  @moduledoc false

  @client_statuses %{
    context_changed: :conflict,
    claim_not_found: :not_found,
    invalid_request: :bad_request,
    nonce_already_used: :conflict,
    response_expired: :gone,
    key_reused_with_different_request: :unprocessable_entity,
    request_in_progress: :conflict,
    verification_failed: :unauthorized,
    fingerprint_too_large: :unprocessable_entity,
    fingerprint_unavailable: :unprocessable_entity,
    key_too_large: :unprocessable_entity,
    key_unavailable: :unprocessable_entity,
    key_unusable: :unprocessable_entity,
    outside_window: :unprocessable_entity,
    key_not_found: :not_found,
    scope_unavailable: :unprocessable_entity,
    invalid_key: :unprocessable_entity,
    invalid_key_role: :unprocessable_entity,
    invalid_window: :unprocessable_entity,
    invalid_nonce_window: :unprocessable_entity,
    invalid_expires_at: :unprocessable_entity,
    invalid_token: :unprocessable_entity,
    malformed_token: :unprocessable_entity,
    invalid_key_id: :unprocessable_entity,
    invalid_namespace: :unprocessable_entity,
    invalid_issued_at: :unprocessable_entity,
    invalid_trust_boundary: :unprocessable_entity,
    invalid_encoding: :unprocessable_entity,
    noncanonical_encoding: :unprocessable_entity,
    noncanonical_envelope: :unprocessable_entity,
    invalid_signature: :unprocessable_entity,
    invalid_message: :unprocessable_entity,
    algorithm_mismatch: :unprocessable_entity,
    unsupported_algorithm: :unprocessable_entity,
    namespace_mismatch: :unprocessable_entity,
    token_too_large: :unprocessable_entity,
    duplicate_field: :unprocessable_entity,
    duplicate_map_key: :unprocessable_entity,
    unsupported_term: :unprocessable_entity,
    limit_exceeded: :unprocessable_entity,
    missing_option: :unprocessable_entity,
    invalid_option: :unprocessable_entity,
    invalid_options: :unprocessable_entity,
    reserved_verification_input: :unprocessable_entity,
    response_rejected: :unprocessable_entity,
    response_rollback: :unprocessable_entity,
    executing_only_in_transaction: :unprocessable_entity,
    executing_only_refused: :unprocessable_entity,
    executing_only_requires_call: :unprocessable_entity
  }

  @retryable_codes [
    :boundary_unavailable,
    :outcome_unrecorded,
    :custody_unavailable,
    :custody_timeout,
    :external_recovery_unavailable,
    :external_effect_unavailable,
    :verification_timeout,
    :outcome_unknown,
    :admission_unavailable,
    :checkout_unavailable,
    :disconnected,
    :worker_timeout,
    :lock_timeout,
    :lock_unavailable,
    :maintenance_timeout,
    :dispatched_unknown,
    :store_failure
  ]

  @server_codes [
    :recovery_context_invalid,
    :custody_contract_violation,
    :verifier_contract_violation,
    :response_contract_mismatch,
    :response_codec_mismatch,
    :response_value_invalid,
    :response_fields_invalid,
    :signing_failed,
    :install_mismatch,
    :store_invariant,
    :replay_relationship_change,
    :invalid_evaluated_at,
    :response_payload_invalid,
    :response_persisted_state_invalid,
    :response_digest_mismatch,
    :response_classifier_failed,
    :response_classifier_invalid,
    :response_codec_failed,
    :response_codec_invalid,
    :response_contract_invalid,
    :response_completion_failed,
    :admission_request_invalid,
    :telemetry_invalid,
    :executing_only_invalid,
    :executing_only_lost,
    :missing_prefix,
    :not_in_transaction,
    :in_transaction,
    :unsupported_isolation,
    :corrupt_payload
  ]

  @known_codes Map.keys(@client_statuses) ++ @retryable_codes ++ @server_codes

  def status(code) do
    case Map.fetch(@client_statuses, code) do
      {:ok, status} -> status
      :error when code in @retryable_codes -> :service_unavailable
      :error -> :internal_server_error
    end
  end

  def public_code(code) when code in @known_codes, do: Atom.to_string(code)
  def public_code(_unknown), do: "internal_error"
end
```
<!-- onetime-errors-helper:end -->

## Replay results

`AshOnetime.replayed?/1` reports `true` on a stored replay and `false` on a tracked
execution. When needed, use the positive replay signal to set an
`Idempotent-Replayed: true` response header in the application's response hook.
See [Replay results](../topics/strategies/replay.md) for results with no replay marker.

Nonce conflicts and replay results keep their usual Ash shape before serialization.
See [Error codes and HTTP status](../reference/errors.md) and
[Single-use redemption links](single-use-redemption-links.md) for the relevant outcomes.
