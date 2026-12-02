# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Changes.ReleaseHold do
  @moduledoc """
  Releases operation holds inside an Ash settling action's transaction.

  See [Operation holds](../../../documentation/topics/strategies/idempotency.md#keep-an-open-operation-s-record).

      change {AshOnetime.Changes.ReleaseHold, reference: :operation_reference}
      change {AshOnetime.Changes.ReleaseHold,
              reference: & &1.operation_reference, resource: ProtectedResource, action: :open}

  `:reference` is an attribute name or a one-argument function of the action's result record.
  Optional `:resource` names the protected resource whose installation to address; it defaults
  to the settling resource. The release uses the settling changeset's tenant and data-layer
  context to resolve the target as the hold's protected action would. Set `:action` to name that
  action when the resource's hold protections resolve to more than one target.

  The action must run in a READ COMMITTED transaction. Release uses the settling action's
  timeout, obeys row security as the caller's role, and commits or rolls back with the action.
  References must be unique within the installation's logical partition (a UUID meets this
  requirement).
  Update actions using this change must set `require_atomic? false` so Ash runs their
  transactional action hooks.
  """

  use Ash.Resource.Change

  alias AshOnetime.Error
  alias AshOnetime.Resource.Info
  alias AshOnetime.Store.{Postgres, Result}

  @opt_schema [
    reference: [type: {:or, [:atom, {:fun, 1}]}, required: true],
    resource: [type: {:spark, Ash.Resource}],
    action: [type: :atom]
  ]

  @doc false
  def opt_schema, do: @opt_schema

  opt_schema = @opt_schema

  defmodule Opts do
    @moduledoc false
    use Spark.Options.Validator, schema: opt_schema
  end

  @impl true
  def init(options) do
    with true <- Keyword.keyword?(options) and map_size(Map.new(options)) == length(options),
         {:ok, validated} <- Opts.validate(options) do
      validate_names(Opts.to_options(validated))
    else
      false -> {:error, "ReleaseHold options must be a keyword list with unique keys"}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp validate_names(options) do
    cond do
      is_nil(options[:reference]) ->
        {:error, "reference must be an attribute or function"}

      Keyword.fetch(options, :resource) == {:ok, nil} ->
        {:error, "resource must be a module"}

      Keyword.fetch(options, :action) == {:ok, nil} ->
        {:error, "action must be an atom naming a protected action"}

      true ->
        {:ok, options}
    end
  end

  @impl true
  def change(changeset, options, _context) do
    Ash.Changeset.after_action(changeset, fn pending, record ->
      with {:ok, target} <- target(pending, options),
           {:ok, reference} <- reference(record, options[:reference]),
           {:ok, _count} <- release(%{target | query_timeout: pending.timeout}, reference) do
        {:ok, record}
      end
    end)
  end

  @impl true
  def batch_change(changesets, options, context),
    do: Enum.map(changesets, &change(&1, options, context))

  @impl true
  def atomic(_changeset, _options, _context),
    do: {:not_atomic, "hold release requires transactional execution"}

  defp target(changeset, options) do
    resource = options[:resource] || changeset.resource

    targets =
      for type <- hold_action_types(resource, options[:action]), uniq: true do
        Postgres.target(resource,
          action_type: type,
          data_layer_context: changeset.context[:data_layer],
          tenant: changeset.to_tenant
        )
      end

    case targets do
      [{:ok, target}] ->
        {:ok, target}

      [%Result{reason: reason}] ->
        {:error, Error.new(reason, "hold release target is unavailable")}

      _other ->
        {:error, Error.new(:invalid_request, "hold release requires a protected action")}
    end
  end

  defp hold_action_types(resource, action) do
    for %{action: name, hold: hold} <- Info.protections(resource),
        not is_nil(hold) and action in [nil, name],
        %{type: type} <- [Ash.Resource.Info.action(resource, name)],
        uniq: true,
        do: type
  end

  defp release(target, reference) do
    case Postgres.release(target, reference) do
      {:ok, count} -> {:ok, count}
      %Result{reason: reason} -> {:error, Error.new(reason, "hold release failed")}
    end
  end

  defp reference(record, source) do
    reference = if is_function(source, 1), do: source.(record), else: Map.get(record, source)
    with :ok <- AshOnetime.Hold.validate_reference(reference), do: {:ok, reference}
  rescue
    _exception -> {:error, Error.new(:invalid_request, "hold release reference is invalid")}
  catch
    _kind, _reason -> {:error, Error.new(:invalid_request, "hold release reference is invalid")}
  end
end
