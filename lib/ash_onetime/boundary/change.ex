# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Boundary.Change do
  @moduledoc """
  Places a conditional context-boundary append on a create action.

  See [Context boundaries](../../../documentation/topics/admission/context-boundary.md).

  The query, cutoff, facts, and tenant are resolved from literal options and
  `{:argument, name}` / `{:attribute, name}` references — action input carries the
  caller's read results, and the append itself runs in the action's transaction via
  `AshOnetime.Boundary.append_if/5`. A changed context fails the action with a typed
  `:context_changed` error carrying the seq that moved; admitted seqs are stamped into
  the record's metadata under `:ash_onetime_boundary`.

      change {AshOnetime.Boundary.Change,
              query: {:all, [tag: {:argument, :context_tag}, type: "refund"]},
              cutoff: {:argument, :context_cutoff},
              facts: {:argument, :context_facts}}
  """

  use Ash.Resource.Change

  alias AshOnetime.{Boundary, Error}

  @reference {:tuple, [{:in, [:argument, :attribute]}, :atom]}
  @opt_schema [
    query: [type: :any, required: true],
    cutoff: [type: @reference, required: true],
    facts: [type: @reference, required: true],
    tenant: [type: {:or, [:string, @reference, {:literal, nil}]}]
  ]

  @doc false
  def opt_schema, do: @opt_schema

  opt_schema = @opt_schema

  defmodule Opts do
    @moduledoc false
    use Spark.Options.Validator, schema: opt_schema
  end

  @impl true
  def init(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, validated} <- Opts.validate(opts),
           :ok <- query_shape(validated.query) do
        {:ok, Opts.to_options(validated)}
      else
        {:error, %Spark.Options.ValidationError{} = error} -> {:error, Exception.message(error)}
        {:error, message} -> {:error, message}
      end
    else
      {:error, "context_boundary change options must be a keyword list"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    changeset
    |> Ash.Changeset.before_action(
      fn pending -> append(pending, opts) end,
      prepend?: true
    )
    |> Ash.Changeset.after_action(
      fn pending, result -> stamp_metadata(pending, result) end,
      prepend?: true
    )
  end

  @impl true
  def batch_change(changesets, opts, context),
    do: Enum.map(changesets, &change(&1, opts, context))

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "context boundary appends require transactional execution"}

  defp append(changeset, opts) do
    with {:ok, query} <- resolve_query(opts[:query], changeset),
         {:ok, cutoff} <- fetch_reference(changeset, opts[:cutoff]),
         {:ok, facts} <- fetch_reference(changeset, opts[:facts]),
         {:ok, tenant} <- resolve_tenant(opts[:tenant], changeset) do
      options = [tenant: tenant, timeout: changeset.timeout]

      case Boundary.append_if(changeset, query, cutoff, facts, options) do
        {:ok, appended} ->
          Ash.Changeset.put_context(changeset, :ash_onetime_boundary, %{
            seqs: Enum.map(appended, & &1.seq)
          })

        {:error, {:context_changed, max_seq}} ->
          {:error, Error.new(:context_changed, "context changed since read", %{max_seq: max_seq})}

        {:error, %Error{}} = error ->
          error
      end
    else
      :error -> {:error, Error.new(:invalid_request, "context boundary reference is missing")}
      {:error, %Error{}} = error -> error
    end
  end

  defp stamp_metadata(changeset, result) do
    case changeset.context[:ash_onetime_boundary] do
      %{seqs: seqs} when is_list(seqs) ->
        {:ok, Ash.Resource.put_metadata(result, :ash_onetime_boundary, %{seqs: seqs})}

      _other ->
        {:ok, result}
    end
  end

  # Compile-time shapes: leaves may be literals or argument/attribute
  # references; the resolved expression is validated by Boundary at runtime.
  defp query_shape({:tag, leaf}), do: leaf_shape(leaf)
  defp query_shape({:type, leaf}), do: leaf_shape(leaf)

  defp query_shape({kind, branches}) when kind in [:any, :all] and is_list(branches) do
    if branches != [] and Enum.all?(branches, &(query_shape(&1) == :ok)) do
      :ok
    else
      {:error, "context_boundary query shape is invalid"}
    end
  end

  defp query_shape({:not, inner}), do: query_shape(inner)
  defp query_shape(_other), do: {:error, "context_boundary query shape is invalid"}

  defp leaf_shape(value) when is_binary(value), do: :ok

  defp leaf_shape({source, name}) when source in [:argument, :attribute] and is_atom(name),
    do: :ok

  defp leaf_shape(_other), do: {:error, "context_boundary query shape is invalid"}

  defp resolve_query({kind, leaf}, changeset) when kind in [:tag, :type] do
    with {:ok, value} <- resolve_leaf(leaf, changeset), do: {:ok, {kind, value}}
  end

  defp resolve_query({kind, branches}, changeset) when kind in [:any, :all] do
    Enum.reduce_while(branches, {:ok, []}, fn branch, {:ok, acc} ->
      case resolve_query(branch, changeset) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, {kind, Enum.reverse(resolved)}}
      :error -> :error
    end
  end

  defp resolve_query({:not, inner}, changeset) do
    with {:ok, resolved} <- resolve_query(inner, changeset), do: {:ok, {:not, resolved}}
  end

  defp resolve_leaf(value, _changeset) when is_binary(value), do: {:ok, value}

  defp resolve_leaf(reference, changeset) do
    with {:ok, value} <- fetch_reference(changeset, reference), do: stringify(value)
  end

  defp resolve_tenant(nil, changeset) do
    case changeset.tenant do
      tenant when is_binary(tenant) -> {:ok, tenant}
      _other -> {:error, Error.new(:invalid_request, "context boundary requires a tenant")}
    end
  end

  defp resolve_tenant(tenant, _changeset) when is_binary(tenant), do: {:ok, tenant}

  defp resolve_tenant(reference, changeset) do
    case fetch_reference(changeset, reference) do
      {:ok, value} -> stringify(value)
      :error -> {:error, Error.new(:invalid_request, "context boundary tenant is missing")}
    end
  end

  defp fetch_reference(changeset, {:argument, name}),
    do: Ash.Changeset.fetch_argument(changeset, name)

  defp fetch_reference(changeset, {:attribute, name}),
    do: Ash.Changeset.fetch_attribute(changeset, name)

  defp stringify(nil), do: :error
  defp stringify(value) when is_binary(value), do: {:ok, value}
  defp stringify(value) when is_atom(value) or is_integer(value), do: {:ok, to_string(value)}
  defp stringify(_other), do: :error
end
