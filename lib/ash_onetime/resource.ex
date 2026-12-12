# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Resource.Response do
  @moduledoc """
  The normalized response contract for a protected action: the codec, the projected field
  allowlist, the result classifier, and codec options.

  See [Resource DSL](../../documentation/reference/resource-dsl.md).

  Returned as the `:response` field of an `AshOnetime.Resource.Protection`. Built by the DSL
  from the `response` entity on a `protect` block; read with `AshOnetime.Resource.Info`.
  Response-size limits are declared on the `protect` block's `limits` option (the single,
  unified vocabulary), not on the `response` entity.
  """
  defstruct [:codec, :classify, :__spark_metadata__, fields: [], codec_opts: []]

  @type t :: %__MODULE__{
          codec: module(),
          classify: module() | nil,
          fields: [atom()],
          codec_opts: Keyword.t(),
          __spark_metadata__: Spark.Dsl.Entity.spark_meta()
        }
end

defmodule AshOnetime.Resource.Recovery do
  @moduledoc """
  Names the authorized recovery and optional pending-list actions and the context module.

  See [Recovery by claim ID](../../documentation/topics/admission/external-effects.md#recovery-by-claim-id).
  """
  defstruct [:action, :context, :pending, :__spark_metadata__]

  @type t :: %__MODULE__{
          action: atom(),
          context: module(),
          pending: atom() | nil,
          __spark_metadata__: Spark.Dsl.Entity.spark_meta()
        }
end

defmodule AshOnetime.Resource.Protection do
  @moduledoc """
  The normalized, per-action keyed-effect declaration produced by an `onetime` `protect` block.

  See [Resource DSL](../../documentation/reference/resource-dsl.md).

  One `Protection` exists per protected action, carrying its strategy (`:idempotency` or
  `:one_time_nonce`), identity scope, key source, fingerprint, response contract, retention,
  replay window, external-effect and hold modules, store-failure policy, and limits. The struct is the
  return type of `AshOnetime.Resource.Info.protection/2` and `protections/1`; read its fields
  directly for introspection.
  """
  defstruct [
    :action,
    :strategy,
    :scope,
    :key,
    :fingerprint,
    :response,
    :retention,
    :response_retention,
    :window,
    :external_effect,
    :recovery,
    :hold,
    :external_lock_timeout_ms,
    :produce,
    on_definite_store_failure: :fail_closed,
    commit: :with_action,
    limits: [],
    executing_only: [],
    __identifier__: nil,
    __spark_metadata__: nil
  ]

  @type t :: %__MODULE__{
          action: atom(),
          strategy: :idempotency | :one_time_nonce,
          scope: [AshOnetime.Scope.component()],
          key: [AshOnetime.KeySource.source()],
          fingerprint: Keyword.t() | nil,
          response: AshOnetime.Resource.Response.t() | nil,
          retention: non_neg_integer() | nil,
          response_retention: non_neg_integer() | nil,
          window: Keyword.t() | nil,
          external_effect: module() | nil,
          recovery: AshOnetime.Resource.Recovery.t() | nil,
          hold: module() | nil,
          external_lock_timeout_ms: pos_integer() | nil,
          on_definite_store_failure: :fail_closed | :execute_untracked,
          commit: :with_action | :independent,
          limits: Keyword.t(),
          executing_only: [atom()],
          produce: module() | nil,
          __identifier__: atom(),
          __spark_metadata__: Spark.Dsl.Entity.spark_meta()
        }
end

defmodule AshOnetime.Resource do
  @moduledoc """
  Spark resource extension for explicit idempotency and one-time nonce protection.

  See [Resource DSL](../../documentation/reference/resource-dsl.md).

  A protected action must choose a strategy and a nonempty scope. Nonce protection has no
  stored-response or external-effect surface and always fails closed.

  Nonce `window` separates acceptance (`max_age`) from optional claim retention
  (`retain_for`, defaulting to `max_age`). Retention must be at least the acceptance
  duration; both include `clock_skew` under the same bounded duration rule.
  """

  @key_source {:or,
               [
                 {:tuple, [{:in, [:client, :argument, :attribute, :external]}, :atom]},
                 {:tuple, [{:literal, :verified}, :atom, :module]},
                 {:tuple, [{:literal, :minted}, :module]}
               ]}
  @scope_component {:or,
                    [
                      {:tuple, [{:in, [:argument, :attribute]}, :atom]},
                      {:tuple, [{:literal, :tenant}, :module]},
                      {:tuple, [{:literal, :static}, :string]}
                    ]}
  @duration_unit {:in, [:second, :minute, :hour, :day]}
  @retention_type {:or, [:pos_integer, {:tuple, [:pos_integer, @duration_unit]}]}
  @window_duration_type {:or, [:non_neg_integer, {:tuple, [:non_neg_integer, @duration_unit]}]}
  @fingerprint_options [
    arguments: [type: {:list, :atom}, default: []],
    attributes: [type: {:list, :atom}, default: []]
  ]
  @window_options [
    max_age: [type: @window_duration_type, required: true],
    clock_skew: [type: @window_duration_type, required: true],
    retain_for: [type: @window_duration_type]
  ]
  @limit_options Enum.map(
                   AshOnetime.Codec.protect_only_ceilings() ++
                     Keyword.new(AshOnetime.Codec.hard_limits()),
                   fn
                     {:verifier_timeout_ms, _ceiling} ->
                       {:verifier_timeout_ms, [type: :pos_integer]}

                     {name, ceiling} ->
                       {name, [type: :pos_integer, default: ceiling]}
                   end
                 )

  @response %Spark.Dsl.Entity{
    name: :response,
    describe: "Declares the response codec, field allowlist, and result classifier.",
    target: AshOnetime.Resource.Response,
    args: [:codec],
    schema: [
      codec: [
        type: :module,
        required: true,
        doc:
          "The module implementing the response codec. Must export " <>
            "`format_tag/0`, `encode/3`, and `decode/4` and yield a tag the store accepts."
      ],
      # rule:dsl-response-unknown-opt
      fields: [
        type: {:list, :atom},
        default: [],
        doc:
          "The stored response's field allowlist. The first tracked caller receives this " <>
            "projection too: an attribute not named here is unavailable to it (returned as " <>
            "`Ash.NotLoaded`), not only to replays. Untracked execution returns the action's " <>
            "own result. A value only the executing caller may receive is declared with " <>
            "`executing_only`, delivered only through `AshOnetime.deliver/2`, and never stored."
      ],
      classify: [
        type: :module,
        doc:
          "The module exporting `classify/2` that decides whether a result is stored, " <>
            "rejected, or rolled back. Required for idempotency strategies."
      ],
      codec_opts: [
        type: :keyword_list,
        default: [],
        doc:
          "Codec-specific options forwarded to the codec: the third argument to `encode/3` " <>
            "and the fourth argument to `decode/4`."
      ]
    ]
  }

  @recovery %Spark.Dsl.Entity{
    name: :recovery,
    describe: "Declares authorized recovery of external effects by claim id.",
    target: AshOnetime.Resource.Recovery,
    schema: [
      action: [type: :atom, required: true, doc: "The transactional Ash recovery action."],
      context: [type: :module, required: true, doc: "The AshOnetime.RecoveryContext module."],
      pending: [type: :atom, doc: "The transactional Ash action that pages unresolved claims."]
    ]
  }

  @protect %Spark.Dsl.Entity{
    name: :protect,
    describe: "Protects one effectful action with explicit keyed-effect semantics.",
    target: AshOnetime.Resource.Protection,
    args: [:action],
    identifier: :action,
    entities: [response: [@response], recovery: [@recovery]],
    singleton_entity_keys: [:response, :recovery],
    schema: [
      action: [
        type: :atom,
        required: true,
        doc: "The name of the Ash action to protect (a create, update, destroy, or action)."
      ],
      strategy: [
        type: {:in, [:idempotency, :one_time_nonce]},
        required: true,
        doc:
          "The keyed-effect strategy: `:idempotency` (replay-safe, stores a response) or " <>
            "`:one_time_nonce` (single-use, no stored response). Every protection must declare one."
      ],
      scope: [
        type: {:list, @scope_component},
        required: true,
        doc:
          "The nonempty identity scope that partitions keyed effects. Components are static " <>
            "strings, tenant/attribute references, or resolver modules; missing scope is an error."
      ],
      key: [
        type: {:or, [@key_source, {:list, @key_source}]},
        required: true,
        doc:
          "The key source that names a single keyed effect within the scope: a client " <>
            "idempotency argument, a verified proof, or a minted token."
      ],
      fingerprint: [
        type: :keyword_list,
        keys: @fingerprint_options,
        doc:
          "Content fingerprint (`arguments:` / `attributes:` lists, at least one input) that " <>
            "distinguishes distinct effects under the same key. Required for `:idempotency`; " <>
            "refused for `:one_time_nonce`."
      ],
      retention: [
        type: @retention_type,
        doc:
          "How long a stored idempotent response is retained before it may be re-executed, " <>
            "as a `{count, unit}` tuple (e.g. `{24, :hour}`)."
      ],
      response_retention: [
        type: @retention_type,
        doc:
          "Replay-response lifetime as a `{count, unit}` tuple. Defaults to `retention` and cannot exceed it. Expiry preserves the claim and returns `:response_expired`."
      ],
      window: [
        type: :keyword_list,
        keys: @window_options,
        doc:
          "Nonce acceptance bounds: `max_age:` and `clock_skew:` as `{count, unit}` tuples. " <>
            "Optional `retain_for:` uses the same duration syntax, defaults to `max_age`, " <>
            "and must be at least `max_age`. Its sum with `clock_skew` must not exceed " <>
            "2_147_483_647 seconds. Retention does not widen acceptance. " <>
            "Applies to `:one_time_nonce` strategies."
      ],
      commit: [
        type: {:in, [:with_action, :independent]},
        default: :with_action,
        doc:
          "Nonce commit boundary. `:with_action` (default) commits the nonce claim inside the " <>
            "protected action's transaction, so an action-body failure rolls the spend back " <>
            "(correct for a single-use authenticator whose retry bears a fresh proof). " <>
            "`:independent` commits the claim in its own transaction before the action body " <>
            "runs, so a body failure leaves the proof spent for the retention window — " <>
            "RFC 9449 §11.1 request-attempt scope (the DPoP replay fence). Applies to " <>
            "`:one_time_nonce` only; rejected for `:idempotency`."
      ],
      hold: [
        type: :module,
        doc:
          "An AshOnetime.Hold module exporting reference/2. Holds a completed idempotency claim for an open operation; release in the settling transaction. References are unique within the installation's logical partition."
      ],
      external_effect: [
        type: :module,
        doc:
          "Optional module exporting the external-effect contract for idempotent actions " <>
            "that must observe or reverse a side effect. Not available for nonce strategies."
      ],
      external_lock_timeout_ms: [
        type: :integer,
        doc:
          "How long a same-key concurrent retry waits on the pre-peer claim lock before " <>
            "failing with `:request_in_progress` (milliseconds; default 2000, ceiling 25000). " <>
            "The lock serializes same-key external retries through the peer call so two " <>
            "executes can never overlap under one operation key (ADR-0010). Requires " <>
            "`external_effect`."
      ],
      executing_only: [
        type: {:list, :atom},
        default: [],
        doc:
          "Names of values only the executing caller may receive. Each is produced once, " <>
            "sealed to the calling process, delivered only through `AshOnetime.deliver/2`, " <>
            "and never stored, cached, logged or replayed. A name must not also appear in " <>
            "the response `fields` or name a field of the returned resource. Requires the " <>
            "`:idempotency` strategy with `:fail_closed`, and either `produce` or " <>
            "`external_effect`."
      ],
      produce: [
        type: :module,
        doc:
          "An `AshOnetime.Producer` module that produces the `executing_only` values for a " <>
            "local execution. External-effect actions produce them from `execute/3` instead."
      ],
      on_definite_store_failure: [
        type: {:in, [:fail_closed, :execute_untracked]},
        default: :fail_closed,
        doc:
          "What to do when the authoritative store is definitively unavailable: " <>
            "`:fail_closed` (reject) or `:execute_untracked` (run once with telemetry, no replay safety)."
      ],
      limits: [
        type: {:keyword_list, @limit_options},
        default: [],
        doc:
          "The single, unified vocabulary of size bounds for this protection. Valid keys: " <>
            "`max_key_bytes`, `max_token_bytes`, `max_scope_components`, `max_fingerprint_bytes`, " <>
            "`verifier_timeout_ms`, and `max_cache_entry_bytes` bound the key/verification/cache " <>
            "paths; `max_response_bytes`, `max_response_depth`, `max_response_nodes`, " <>
            "`max_response_entries`, and `max_response_scalar_bytes` bound the response payload " <>
            "(structural limits). Each is a positive integer at or below its package ceiling. " <>
            "Unknown keys are rejected at compile time. Response bounds apply only to idempotent " <>
            "strategies (which store a payload); nonce strategies accept the keys but do not " <>
            "encode a response."
      ]
    ]
  }

  @onetime %Spark.Dsl.Section{
    name: :onetime,
    describe: "Protect effectful Ash actions with explicit keyed-effect semantics.",
    schema: [
      install: [type: :atom, doc: "Supervised AshOnetime.Install for this resource's store."]
    ],
    entities: [@protect]
  }

  @context_boundary %Spark.Dsl.Section{
    name: :context_boundary,
    describe:
      "Opts a resource into conditional-append context boundaries over an append-only " <>
        "fact table (see `AshOnetime.Boundary`).",
    schema: [
      fact_table: [
        type: :string,
        required: true,
        doc:
          "The append-only fact table backing this resource's context boundary: a lowercase " <>
            "SQL identifier of at most 48 bytes (letters, digits, underscore, starting with a " <>
            "letter), without the reserved `ash_onetime_` prefix. Create it with " <>
            "`mix ash_onetime.gen.migrations --fact-tables`."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@onetime, @context_boundary],
    transformers: [AshOnetime.Resource.Transformer],
    verifiers: [AshOnetime.Resource.Verifier]
end
