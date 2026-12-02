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
  alias AshOnetime.Error

  def status(code), do: Error.http_status(code) || 500

  def public_code(code) do
    if Error.category(code), do: Atom.to_string(code), else: "internal_error"
  end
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
