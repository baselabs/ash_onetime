# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Transaction do
  @moduledoc """
  Transaction-owned idempotency and one-time nonce admission.

  See [Transaction-owned admission](../../documentation/topics/admission/transaction-owned-admission.md).

  This boundary is for hosts that already own one authoritative Ecto transaction and need
  `ash_onetime` admission to commit or roll back with the host's effect. It never starts or
  commits a transaction. Admission and completion require an existing PostgreSQL
  `READ COMMITTED` transaction. The stored nonce deadline read can also run outside one.

  `:operation` is a local-code `{module, action}` pair. `:partition`, `:scope`, and `:key` are
  exact bounded UTF-8 binaries. A logical partition isolates otherwise identical locators in one
  store installation without importing a host application's tenant or actor types.

  The locator passed to `nonce_retention_deadline/2` is a capability. The host must
  authorize the caller's access to the operation, partition, scope, key, and schema;
  this module does not perform actor authorization.
  """

  alias AshOnetime.{Error, Fingerprint, Verified}
  alias AshOnetime.Store.{Claim, Postgres, Result}

  @max_identity_bytes 4_096
  @max_codec_bytes 128
  @prefix_option [type: {:or, [:string, {:literal, nil}]}]
  @locator_options [
    operation: [type: {:tuple, [:module, :atom]}, required: true],
    partition: [type: :string, required: true],
    prefix: @prefix_option,
    scope: [type: :string, required: true],
    key: [type: :string, required: true]
  ]

  @install_option [type: :module]

  @idempotency_options Spark.Options.new!(
                         @locator_options ++
                           [
                             fingerprint: [type: :string, required: true],
                             retention_seconds: [type: :pos_integer, required: true],
                             codec: [type: :string, required: true],
                             install: @install_option
                           ]
                       )
  @nonce_options Spark.Options.new!(
                   @locator_options ++
                     [
                       verified: [type: {:list, {:struct, Verified}}, required: true],
                       max_age: [type: :non_neg_integer, required: true],
                       retain_for: [type: :non_neg_integer],
                       clock_skew: [type: :non_neg_integer, required: true],
                       clock: [type: :module, default: AshOnetime.Clock],
                       install: @install_option
                     ]
                 )
  @nonce_locator_options Spark.Options.new!(@locator_options)
  # Hold owns reference type and byte validation after the request options are checked.
  @release_options Spark.Options.new!(
                     partition: [type: :string, required: true],
                     prefix: @prefix_option,
                     reference: [type: :any, required: true]
                   )
  @completion_options Spark.Options.new!(hold: [type: :any])

  defmodule Admission do
    @moduledoc false

    @enforce_keys [:claim_id, :owner, :target, :request, :claim, :codec]
    defstruct [:claim_id, :owner, :target, :request, :claim, :codec]

    @opaque t :: %__MODULE__{
              claim_id: Ecto.UUID.t(),
              owner: pid(),
              target: AshOnetime.Store.Postgres.Target.t(),
              request: AshOnetime.Store.Claim.Request.t(),
              claim: AshOnetime.Store.Claim.t(),
              codec: binary()
            }
  end

  @typedoc "Opaque fresh idempotency admission returned by `idempotency/2`."
  @opaque admission :: %Admission{}

  @doc """
  Reserves an idempotency key inside the caller's current transaction.

  Returns `{:execute, admission}` for a new request, `{:replay, exact_bytes}` for a completed
  matching request, or a typed `AshOnetime.Error`. Reusing the locator with a different
  fingerprint returns `:key_reused_with_different_request`; an incomplete matching request
  returns `:request_in_progress`; a completed matching request whose stored response has
  passed its retention returns `:response_expired` while the key stays reserved.
  """
  @spec idempotency(Ecto.Repo.t(), keyword()) ::
          {:execute, admission()} | {:replay, binary()} | {:error, Error.t()}
  def idempotency(repo, options) when is_atom(repo) and is_list(options) do
    with {:ok, options} <- validate_options(options, @idempotency_options),
         {:ok, common} <- common(repo, options),
         fingerprint when byte_size(fingerprint) == 32 <- options[:fingerprint],
         codec = options[:codec],
         :ok <- bounded_utf8(codec, @max_codec_bytes),
         {:ok, request} <-
           Claim.idempotency(
             operation_hash: common.operation_hash,
             scope_hash: common.scope_hash,
             key_hash: common.key_hash,
             fingerprint: fingerprint,
             retention_seconds: options[:retention_seconds]
           ) do
      common.target
      |> Postgres.claim(request)
      |> resolve_idempotency(common.target, request, codec)
    else
      {:error, %Error{} = error} -> {:error, error}
      _other -> invalid_request()
    end
  rescue
    _exception -> unavailable()
  catch
    kind, reason -> contain_or_propagate(kind, reason)
  end

  def idempotency(_repo, _options), do: invalid_request()

  @doc """
  Reserves a one-time nonce inside the caller's current transaction.

  `:verified` must contain trusted `AshOnetime.Verified` facts whose exact key equals `:key`.
  A collision returns the typed `:nonce_already_used` error. No response payload is created.

  `:max_age` and `:clock_skew` bound acceptance in seconds. Optional `:retain_for`
  keeps the claim longer without accepting older proofs. It defaults to `:max_age`
  and must be an integer at least that large, with `retain_for + clock_skew <= 2_147_483_647`.
  With explicit retention,
  a verified late replay returns `:nonce_already_used` through the stored deadline,
  inclusive, and `:invalid_nonce_window` after it regardless of cleanup timing.
  A proof whose acceptance deadline (`issued_at + max_age + clock_skew` plus the cleanup
  margin) is at or before the store's nonce cleanup bound returns `:invalid_nonce_window`
  once cleanup has removed its claim.
  """
  @spec nonce(Ecto.Repo.t(), keyword()) :: :ok | {:error, Error.t()}
  def nonce(repo, options) when is_atom(repo) and is_list(options) do
    with {:ok, options} <- validate_options(options, @nonce_options),
         {:ok, common} <- common(repo, options),
         verified when verified != [] <- options[:verified],
         true <- Enum.all?(verified, &verified_for_key?(&1, common.key)),
         {:ok, request} <-
           Claim.nonce(
             [
               operation_hash: common.operation_hash,
               scope_hash: common.scope_hash,
               key_hash: common.key_hash,
               verified: verified,
               max_age: options[:max_age],
               clock_skew: options[:clock_skew],
               clock: options[:clock]
             ] ++ Keyword.take(options, [:retain_for])
           ) do
      common.target
      |> Postgres.claim(request)
      |> resolve_nonce(common.target, request)
    else
      {:error, %Error{} = error} -> {:error, error}
      _other -> invalid_request()
    end
  rescue
    _exception -> unavailable()
  catch
    kind, reason -> contain_or_propagate(kind, reason)
  end

  def nonce(_repo, _options), do: invalid_request()

  @doc """
  Reads a nonce claim's stored retention deadline without reserving or extending it.

  Supply the same `:operation`, `:partition`, `:scope`, `:key`, and optional `:prefix`
  used by `nonce/2`. Returns `{:ok, datetime}`, `:not_found`, or a typed error. No
  transaction is required; inside a transaction it observes that transaction's writes.
  The query uses a savepoint so a query error preserves the caller's transaction.
  The deadline includes clock skew and the cleanup safety margin. Cleanup is eligible
  strictly after it; the row may remain longer until cleanup runs. This read is an
  observation, never permission to execute an effect. The locator is a capability that
  the host must authorize before calling; no actor authorization runs here.
  """
  @spec nonce_retention_deadline(Ecto.Repo.t(), keyword()) ::
          {:ok, DateTime.t()} | :not_found | {:error, Error.t()}
  def nonce_retention_deadline(repo, options) when is_atom(repo) and is_list(options) do
    with {:ok, options} <- validate_options(options, @nonce_locator_options),
         {:ok, common} <- common(repo, options) do
      case Postgres.nonce_retention_deadline(
             common.target,
             common.operation_hash,
             common.scope_hash,
             common.key_hash
           ) do
        {:ok, %DateTime{}} = found -> found
        :not_found -> :not_found
        %Result{} = result -> result_error(result)
      end
    end
  rescue
    _exception -> unavailable()
  catch
    kind, reason -> contain_or_propagate(kind, reason)
  end

  def nonce_retention_deadline(_repo, _options), do: invalid_request()

  @doc """
  Completes a fresh idempotency admission with exact response bytes.

  Completion must run in the same process and caller-owned transaction as `idempotency/2`.
  The codec selected during admission, the SHA-256 digest, and the exact bytes are bound
  atomically to the claim.
  """
  @spec complete(admission(), binary()) :: :ok | {:error, Error.t()}
  def complete(admission, payload), do: complete(admission, payload, [])

  @doc """
  Completes an admission, optionally holding its claim for an open operation.

  `hold: reference` atomically sets a hold with completion. The reference must be a valid
  1..255-byte UTF-8 binary without NUL and unique within the installation's logical partition.
  Release it in the caller's settling transaction with `release/2`; otherwise it is retained
  forever. Only the `:hold` option is accepted, without duplicates.
  """
  @spec complete(admission(), binary(), keyword()) :: :ok | {:error, Error.t()}
  def complete(%Admission{owner: owner} = admission, payload, options)
      when owner == self() and is_binary(payload) and is_list(options) do
    with {:ok, options} <- validate_options(options, @completion_options),
         :ok <- completion_options(options) do
      digest = :crypto.hash(:sha256, payload)

      admission.target
      |> Postgres.complete(admission.claim, admission.codec, digest, payload, options[:hold])
      |> resolve_completion(admission, digest, payload, options[:hold])
    end
  rescue
    _exception -> unavailable()
  catch
    kind, reason -> contain_or_propagate(kind, reason)
  end

  def complete(_admission, _payload, _options), do: invalid_request()

  @doc """
  Releases every visible held claim with `:reference` in exactly `:partition` and optional
  `:prefix`, using the caller's existing READ COMMITTED transaction. Never starts or commits
  a transaction. Unknown references return `{:ok, 0}`. Accepts exactly these options, without
  duplicates. References have the same bounds as `complete/3`.

  Release runs as the caller's database role and obeys row security. It resets retention to
  at least its full window from release, never shortening the existing deadline. The caller
  must authorize the installation and logical partition being addressed.
  """
  @spec release(Ecto.Repo.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def release(repo, options) when is_atom(repo) and is_list(options) do
    with {:ok, options} <- validate_options(options, @release_options),
         partition = options[:partition],
         :ok <- bounded_utf8(partition, 255),
         :ok <- valid_prefix(options[:prefix]),
         :ok <- AshOnetime.Hold.validate_reference(options[:reference]) do
      case Postgres.release(
             Postgres.for_repo(repo, options[:prefix], logical_partition: partition),
             options[:reference]
           ) do
        {:ok, count} -> {:ok, count}
        %Result{} = result -> result_error(result)
      end
    end
  rescue
    _exception -> unavailable()
  catch
    kind, reason -> contain_or_propagate(kind, reason)
  end

  def release(_repo, _options), do: invalid_request()

  defp completion_options([]), do: :ok
  defp completion_options(hold: reference), do: AshOnetime.Hold.validate_reference(reference)
  defp completion_options(_options), do: invalid_request()

  @doc """
  Returns the claim UUID of a fresh admission.

  `Admission` is opaque by contract; this is the one sanctioned accessor. The
  UUID is the durable address of the claim inside the store — persisting it
  lets a host correlate its own invocation records with the claim (and hand
  the unchanged UUID to an external execute/recover peer). A pure read: no
  process, transaction, or store interaction.
  """
  @spec claim_id(admission()) :: Ecto.UUID.t()
  def claim_id(%Admission{claim_id: claim_id}), do: claim_id

  defp common(repo, options) do
    with {:ok, operation_hash} <- operation_hash(Keyword.get(options, :operation)),
         partition = options[:partition],
         :ok <- bounded_utf8(partition, 255),
         scope = options[:scope],
         :ok <- bounded_utf8(scope, @max_identity_bytes),
         key = options[:key],
         :ok <- bounded_utf8(key, @max_identity_bytes),
         {:ok, scope_hash} <- identity_hash(:transaction_scope, scope),
         {:ok, key_hash} <- identity_hash(:transaction_key, key),
         prefix <- Keyword.get(options, :prefix),
         # rule:transaction-prefix-validation
         :ok <- valid_prefix(prefix),
         target <-
           Postgres.for_repo(repo, prefix,
             logical_partition: partition,
             install: options[:install]
           ) do
      {:ok,
       %{
         target: target,
         operation_hash: operation_hash,
         scope_hash: scope_hash,
         key_hash: key_hash,
         key: key
       }}
    end
  end

  defp operation_hash({module, action}) when is_atom(module) and is_atom(action) do
    Fingerprint.compute(%{
      domain: :transaction_operation,
      module: Atom.to_string(module),
      action: Atom.to_string(action)
    })
  end

  defp operation_hash(_operation), do: invalid_request()

  defp identity_hash(domain, value), do: Fingerprint.compute(%{domain: domain, value: value})

  defp valid_prefix(nil), do: :ok
  defp valid_prefix(value) when is_binary(value), do: bounded_utf8(value, 63)
  defp valid_prefix(_value), do: invalid_request()

  defp contain_or_propagate(
         :throw,
         {DBConnection, connection_reference, _reason} = rollback
       )
       when is_reference(connection_reference),
       # rule:transaction-boundary-rollback-propagation
       do: throw(rollback)

  defp contain_or_propagate(_kind, _reason), do: unavailable()

  defp resolve_idempotency(
         %Result{status: :admitted, transaction: :open, claim: %Claim{} = claim},
         target,
         request,
         codec
       ) do
    if admitted_claim?(claim, target, request) do
      {:execute,
       %Admission{
         claim_id: claim.id,
         owner: self(),
         target: target,
         request: request,
         claim: claim,
         codec: codec
       }}
    else
      invariant_error()
    end
  end

  defp resolve_idempotency(
         %Result{
           status: :complete,
           transaction: :open,
           claim: %Claim{} = claim,
           payload: payload
         },
         target,
         request,
         codec
       )
       when is_binary(payload) do
    cond do
      not locator_matches?(claim, target, request) ->
        invariant_error()

      not digest_matches?(claim.fingerprint, request.fingerprint) ->
        fingerprint_error()

      claim.response_codec != codec ->
        invariant_error()

      not digest_matches?(:crypto.hash(:sha256, payload), claim.response_digest) ->
        invariant_error()

      true ->
        {:replay, payload}
    end
  end

  defp resolve_idempotency(
         %Result{status: :processing, transaction: :open, claim: %Claim{} = claim},
         target,
         request,
         _codec
       ) do
    cond do
      not locator_matches?(claim, target, request) -> invariant_error()
      not digest_matches?(claim.fingerprint, request.fingerprint) -> fingerprint_error()
      true -> {:error, Error.new(:request_in_progress, "request is already processing")}
    end
  end

  defp resolve_idempotency(
         %Result{status: :complete_expired, transaction: :open, claim: %Claim{} = claim},
         target,
         request,
         _codec
       ) do
    cond do
      not locator_matches?(claim, target, request) -> invariant_error()
      not digest_matches?(claim.fingerprint, request.fingerprint) -> fingerprint_error()
      true -> {:error, Error.new(:response_expired, "stored response has expired")}
    end
  end

  defp resolve_idempotency(%Result{status: :failure} = result, _target, _request, _codec),
    do: result_error(result)

  defp resolve_idempotency(_result, _target, _request, _codec), do: invariant_error()

  defp resolve_nonce(
         %Result{status: :admitted, transaction: :open, claim: %Claim{} = claim},
         target,
         request
       ) do
    if admitted_nonce?(claim, target, request), do: :ok, else: invariant_error()
  end

  defp resolve_nonce(
         %Result{status: :collision, transaction: :open, claim: %Claim{} = claim},
         target,
         request
       ) do
    if locator_matches?(claim, target, request) do
      {:error, Error.new(:nonce_already_used, "nonce was already used")}
    else
      invariant_error()
    end
  end

  defp resolve_nonce(%Result{status: :failure} = result, _target, _request),
    do: result_error(result)

  defp resolve_nonce(_result, _target, _request), do: invariant_error()

  defp resolve_completion(
         %Result{
           status: :complete,
           transaction: :open,
           claim: %Claim{} = claim,
           payload: stored
         },
         admission,
         digest,
         payload,
         reference
       ) do
    if locator_matches?(claim, admission.target, admission.request) and
         claim.id == admission.claim.id and claim.state == :complete and
         claim.response_codec == admission.codec and claim.hold_reference == reference and
         stored == payload and
         digest_matches?(claim.response_digest, digest) do
      :ok
    else
      invariant_error()
    end
  end

  defp resolve_completion(
         %Result{status: :failure} = result,
         _admission,
         _digest,
         _payload,
         _reference
       ),
       do: result_error(result)

  defp resolve_completion(_result, _admission, _digest, _payload, _reference),
    do: invariant_error()

  defp admitted_claim?(claim, target, request) do
    locator_matches?(claim, target, request) and claim.id == request.id and
      claim.state == :processing and digest_matches?(claim.fingerprint, request.fingerprint) and
      is_nil(claim.response_partition) and is_nil(claim.response_codec) and
      is_nil(claim.response_digest)
  end

  defp admitted_nonce?(claim, target, request) do
    locator_matches?(claim, target, request) and claim.id == request.id and
      is_nil(claim.state) and is_struct(claim.issued_at, DateTime) and
      is_binary(claim.verifier_id)
  end

  defp locator_matches?(claim, target, request) do
    claim.strategy == request.strategy and claim.logical_partition == target.logical_partition and
      digest_matches?(claim.operation_hash, request.operation_hash) and
      digest_matches?(claim.scope_hash, request.scope_hash) and
      digest_matches?(claim.key_hash, request.key_hash)
  end

  defp digest_matches?(left, right)
       when is_binary(left) and byte_size(left) == 32 and is_binary(right) and
              byte_size(right) == 32,
       do: :crypto.hash_equals(left, right)

  defp digest_matches?(_left, _right), do: false

  defp verified_for_key?(%Verified{key: key}, expected), do: key == expected
  defp verified_for_key?(_verified, _expected), do: false

  defp validate_options(options, schema) do
    with true <- Keyword.keyword?(options) and map_size(Map.new(options)) == length(options),
         {:ok, validated} <- Spark.Options.validate(options, schema) do
      {:ok, validated}
    else
      _invalid -> invalid_request()
    end
  end

  defp bounded_utf8(value, maximum) do
    if byte_size(value) in 1..maximum and String.valid?(value) and
         not String.contains?(value, <<0>>) do
      :ok
    else
      invalid_request()
    end
  end

  defp result_error(%Result{reason: reason}) when is_atom(reason),
    do: {:error, Error.new(reason, "authoritative admission store failed")}

  defp result_error(_result), do: unavailable()

  defp fingerprint_error,
    do:
      {:error,
       Error.new(:key_reused_with_different_request, "key was reused with a different request")}

  defp invariant_error,
    do: {:error, Error.new(:store_invariant, "store result violated an invariant")}

  defp invalid_request,
    do: {:error, Error.new(:invalid_request, "transaction admission request is invalid")}

  defp unavailable,
    do: {:error, Error.new(:admission_unavailable, "transaction admission is unavailable")}
end
