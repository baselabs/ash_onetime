# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Resource.Verifier do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info, as: ResourceInfo
  alias Ash.Resource.Verifiers.VerifyGenericActionReactorInputs
  alias AshOnetime.Resource.ContextBoundary
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  require AshOnetime.Install

  @impl true
  def verify(dsl_state) do
    raw = Verifier.get_entities(dsl_state, [:onetime])

    index =
      Verifier.get_persisted(
        dsl_state,
        :ash_onetime_protections,
        %{ordered: [], by_action: %{}}
      )

    case verify_index_count(dsl_state, raw, index) do
      :ok ->
        with :ok <- verify_required_shape(dsl_state, index.ordered),
             :ok <- verify_context_boundary(dsl_state),
             :ok <- verify_install(dsl_state, index.ordered),
             :ok <- verify_wrappers(dsl_state, index.ordered) do
          verify_original_runs(dsl_state, index.ordered)
        end

      error ->
        error
    end
  end

  defp verify_install(_dsl_state, []), do: :ok

  defp verify_install(dsl_state, _protections) do
    install = Verifier.get_option(dsl_state, [:onetime], :install, nil)

    if AshOnetime.Install.enforced?() do
      verify_declared_install(dsl_state, install)
    else
      :ok
    end
  end

  defp verify_declared_install(dsl_state, install) do
    if is_atom(install) and not is_nil(install) and
         match?({:module, _}, Code.ensure_compiled(install)) and
         AshOnetime.Install.declared?(install) do
      :ok
    else
      {:error, verifier_error(dsl_state, "protected actions require an AshOnetime.Install")}
    end
  end

  # The fact table lives in the resource's own PostgreSQL schema, resolved the
  # same way the claims store resolves its target — a non-Postgres resource
  # cannot back one, and the table name must be a valid unreserved identifier
  # (the same rules the migration generator enforces).
  defp verify_context_boundary(dsl_state) do
    case Verifier.get_option(dsl_state, [:context_boundary], :fact_table, nil) do
      nil ->
        :ok

      fact_table ->
        postgres? = Verifier.get_persisted(dsl_state, :data_layer) == AshPostgres.DataLayer

        case {postgres?, ContextBoundary.validate_fact_table(fact_table)} do
          {false, _} ->
            {:error,
             context_boundary_error(dsl_state, "context_boundary requires AshPostgres.DataLayer")}

          {_, {:ok, _validated}} ->
            :ok

          {_, {:error, message}} ->
            {:error, context_boundary_error(dsl_state, message)}
        end
    end
  end

  defp context_boundary_error(dsl_state, message) do
    DslError.exception(
      module: Verifier.get_persisted(dsl_state, :module),
      path: [:context_boundary],
      message: message
    )
  end

  # Recheck explicit strategy, nonempty scope, and key after transformation.
  # Malformed protections must fail compilation even if a transformer check regresses.
  # This pure validator returns :ok or a DslError.
  # It cannot grant admission or supply trusted runtime facts.
  @doc false
  def verify_required_shape(dsl_state, protections) do
    Enum.reduce_while(protections, :ok, fn protection, :ok ->
      cond do
        is_nil(protection.strategy) ->
          {:halt, verifier_error(dsl_state, "strategy is required and has no default")}

        protection.strategy not in [:idempotency, :one_time_nonce] ->
          {:halt, verifier_error(dsl_state, "strategy must be :idempotency or :one_time_nonce")}

        is_nil(protection.scope) ->
          {:halt, verifier_error(dsl_state, "scope is required and has no global fallback")}

        is_nil(protection.key) ->
          {:halt, verifier_error(dsl_state, "key is required")}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # A Reactor step can reference this resource. Read the original declarations
  # after compilation, when Ash can inspect both modules.
  defp verify_original_runs(dsl_state, protections) do
    actions =
      for protection <- protections,
          %{type: :action, run: {AshOnetime.GenericAction, opts}} = action <-
            [ResourceInfo.action(dsl_state, protection.action)] do
        %{action | run: Keyword.fetch!(opts, :original)}
      end

    case actions do
      [] ->
        :ok

      actions ->
        dsl_state
        |> put_in([[:actions], :entities], actions)
        |> VerifyGenericActionReactorInputs.verify()
    end
  end

  defp verify_index_count(dsl_state, raw, index) do
    if length(raw) == length(index.ordered) and map_size(index.by_action) == length(index.ordered) do
      :ok
    else
      verifier_error(dsl_state, "normalized protection index does not match declared protections")
    end
  end

  defp verify_wrappers(dsl_state, protections) do
    Enum.reduce_while(protections, :ok, fn protection, :ok ->
      action = ResourceInfo.action(dsl_state, protection.action)

      valid? = valid_wrapper?(dsl_state, action, protection)

      if valid? do
        {:cont, :ok}
      else
        {:halt,
         verifier_error(dsl_state, "protected action is missing exactly one runtime wrapper")}
      end
    end)
  end

  defp valid_wrapper?(
         _dsl_state,
         %{
           type: :action,
           run: {AshOnetime.GenericAction, opts},
           preparations: preparations
         },
         protection
       ) do
    package =
      Enum.filter(preparations, fn
        %Ash.Resource.Preparation{preparation: {AshOnetime.GenericAction, _opts}} -> true
        _other -> false
      end)

    opts[:protection] == protection and
      match?({_module, _opts}, opts[:original]) and length(package) == 1 and
      List.last(preparations) == hd(package) and
      package_protection(hd(package)) == opts[:protection]
  end

  defp valid_wrapper?(
         dsl_state,
         %{type: type, changes: changes, notifiers: action_notifiers},
         protection
       )
       when type in [:create, :update, :destroy] do
    package_count =
      Enum.count(changes, fn
        %{change: {AshOnetime.Change, opts}} ->
          match?(%AshOnetime.Resource.Protection{}, opts[:protection])

        _other ->
          false
      end)

    resource_notifiers = ResourceInfo.notifiers(dsl_state)

    package_count == 1 and package_change?(List.first(changes), protection) and
      resource_notifiers ++ action_notifiers == []
  end

  defp valid_wrapper?(_dsl_state, _action, _protection), do: false

  defp package_change?(%{change: {AshOnetime.Change, opts}}, protection),
    do: opts[:protection] == protection

  defp package_change?(_change, _protection), do: false

  defp package_protection(%Ash.Resource.Preparation{
         preparation: {AshOnetime.GenericAction, opts}
       }),
       do: opts[:protection]

  defp verifier_error(dsl_state, message) do
    {:error,
     DslError.exception(
       module: Verifier.get_persisted(dsl_state, :module),
       path: [:onetime],
       message: message
     )}
  end
end
