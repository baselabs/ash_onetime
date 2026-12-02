# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Recovery.Binding do
  @moduledoc false

  alias AshOnetime.{Canonical, Error}

  @enforce_keys [:context, :tenant, :codec, :response_digest, :digest]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          context: binary(),
          tenant: binary(),
          codec: binary(),
          response_digest: binary(),
          digest: binary()
        }

  def capture(declaration, subject, context, contract) do
    with {:ok, version, value} <- capture_value(declaration, subject, context),
         true <- is_integer(version) and version >= 0,
         {:ok, bytes} <- Canonical.encode(envelope(version, value)),
         # Canonical establishes the traversal bounds before inspecting the value vocabulary.
         # rule:recovery-binding-vocabulary
         true <- atom_free?(value),
         {:ok, tenant} <- tenant(subject.to_tenant) do
      codec = contract.codec.format_tag()
      digest = digest(bytes, tenant, codec, contract.digest)

      {:ok,
       %__MODULE__{
         context: bytes,
         tenant: tenant,
         codec: codec,
         response_digest: contract.digest,
         digest: digest
       }}
    else
      _other -> invalid()
    end
  rescue
    _exception -> invalid()
  catch
    _kind, _reason -> invalid()
  end

  def tenant(value) when is_binary(value) or is_integer(value) or is_nil(value),
    do: Canonical.encode(value)

  def tenant(value) when is_atom(value), do: Canonical.encode(["atom", Atom.to_string(value)])

  def tenant(_value), do: invalid()

  def authorize(%__MODULE__{tenant: tenant} = binding, %{context: callback}, tenant, context) do
    # rule:recovery-owner-authorize
    with version when is_integer(version) and version > 0 <- callback.version(),
         {:ok, value} <- decode(binding, version),
         :ok <- callback.authorize(value, context) do
      {:ok, value}
    else
      _other -> :forbidden
    end
  rescue
    _exception -> :forbidden
  catch
    _kind, _reason -> :forbidden
  end

  def authorize(_binding, _declaration, _tenant, _context), do: :forbidden

  # The partial indexes and lookup queries need the same constant expression.
  def owned_context_predicate do
    {:ok, bytes} = Canonical.encode(envelope(0, nil))
    "recovery_context <> pg_catalog.decode('#{Base.encode16(bytes, case: :lower)}', 'hex')"
  end

  def value(nil, _callback), do: {:ok, nil}

  def value(%__MODULE__{} = binding, nil), do: decode(binding, 0)

  def value(%__MODULE__{} = binding, callback) do
    case decode(binding, callback.version()) do
      {:error, %Error{}} -> decode(binding, 0)
      success -> success
    end
  end

  defp decode(binding, version) do
    # rule:recovery-binding-version
    with true <- consistent?(binding),
         {:ok, %{"version" => ^version, "value" => value, "cursor_salt" => salt} = envelope} <-
           Canonical.Decoder.decode(binding.context),
         true <- map_size(envelope) == 3 and byte_size(salt) == 32 and atom_free?(value) do
      {:ok, value}
    else
      _other -> invalid()
    end
  end

  def keyed_match(nil, _current), do: :ok

  def keyed_match(
        %__MODULE__{tenant: tenant} = admitted,
        %__MODULE__{tenant: tenant} = current
      ) do
    with true <- consistent?(admitted),
         {:ok, content} <- canonical_content(admitted.context),
         {:ok, prepared} <- canonical_content(current.context),
         true <- content == prepared or content == {0, nil} do
      if admitted.codec == current.codec and admitted.response_digest == current.response_digest,
        do: :ok,
        else: :response_contract_mismatch
    else
      _invalid -> :claim_not_found
    end
  end

  def keyed_match(_admitted, _current), do: :claim_not_found

  defp canonical_content(bytes) do
    with {:ok, %{"version" => version, "value" => value}} <- Canonical.Decoder.decode(bytes),
         do: {:ok, {version, value}}
  end

  defp envelope(0, nil), do: %{"version" => 0, "value" => nil, "cursor_salt" => <<0::256>>}

  defp envelope(version, value) do
    %{"version" => version, "value" => value, "cursor_salt" => :crypto.strong_rand_bytes(32)}
  end

  def response_matches?(nil, _contract), do: true

  def response_matches?(%__MODULE__{} = binding, contract) do
    binding.codec == contract.codec.format_tag() and
      binding.response_digest == contract.digest
  end

  def columns(nil), do: [nil, nil, nil, nil, nil]

  def columns(%__MODULE__{} = binding),
    do: [binding.context, binding.tenant, binding.codec, binding.response_digest, binding.digest]

  def from_columns([nil, nil, nil, nil, nil]), do: nil

  def from_columns([context, tenant, codec, response_digest, digest]) do
    %__MODULE__{
      context: context,
      tenant: tenant,
      codec: codec,
      response_digest: response_digest,
      digest: digest
    }
  end

  defp capture_value(nil, _subject, _context), do: {:ok, 0, nil}

  defp capture_value(%{context: callback}, subject, context) do
    with version when is_integer(version) and version > 0 <- callback.version(),
         {:ok, value} <- callback.capture(subject, context) do
      {:ok, version, value}
    end
  end

  defp consistent?(%{
         context: context,
         tenant: tenant,
         codec: codec,
         response_digest: response,
         digest: stored
       })
       when is_binary(context) and is_binary(tenant) and is_binary(codec) and
              is_binary(response) and is_binary(stored) do
    digest(context, tenant, codec, response) == stored
  end

  defp consistent?(_binding), do: false

  defp digest(context, tenant, codec, response) do
    :crypto.hash(:sha256, [
      <<byte_size(context)::32, byte_size(tenant)::32, byte_size(codec)::32>>,
      context,
      tenant,
      codec,
      response
    ])
  end

  defp atom_free?(value)
       when is_nil(value) or is_boolean(value) or is_integer(value) or is_binary(value),
       do: true

  defp atom_free?(value) when is_list(value), do: Enum.all?(value, &atom_free?/1)

  defp atom_free?(value) when is_map(value) do
    Enum.all?(value, fn {key, entry} ->
      is_binary(key) and String.valid?(key) and atom_free?(entry)
    end)
  end

  defp atom_free?(_value), do: false

  defp invalid,
    do: {:error, Error.new(:recovery_context_invalid, "claim recovery context is invalid")}
end
