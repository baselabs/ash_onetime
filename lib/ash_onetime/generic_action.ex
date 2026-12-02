# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.GenericAction do
  @moduledoc false
  use Ash.Resource.Actions.Implementation
  @behaviour Ash.Resource.Preparation

  alias Ash.Resource.Actions.Implementation

  @infer_generic_action_reactors? Application.compile_env(
                                    :ash,
                                    :infer_generic_action_reactors?,
                                    true
                                  )

  @opt_schema [protection: [type: {:struct, AshOnetime.Resource.Protection}, required: true]]

  @doc false
  def opt_schema, do: @opt_schema

  opt_schema = @opt_schema

  defmodule Opts do
    @moduledoc false
    use Spark.Options.Validator, schema: opt_schema
  end

  @impl Ash.Resource.Preparation
  def init(opts) do
    case Opts.validate(opts) do
      {:ok, options} -> {:ok, Opts.to_options(options)}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @impl Ash.Resource.Preparation
  def supports(_opts), do: [Ash.ActionInput]

  @impl Ash.Resource.Preparation
  def prepare(%Ash.ActionInput{} = input, opts, context) do
    protection = Keyword.fetch!(opts, :protection)

    case protection.executing_only do
      [] -> install(input, protection, context)
      names -> install_delivery(input, protection, names, context)
    end
  end

  defp install(input, protection, context) do
    input
    # rule:generic-preparation
    |> Ash.ActionInput.before_action(
      fn pending -> reserve(pending, protection, context, nil) end,
      prepend?: true
    )
    |> Ash.ActionInput.after_action(fn final_input, result -> complete(final_input, result) end)
  end

  # Executing-only delivery (§2.7.3, §2.7.6). Every build makes a fresh cell, captured by
  # the prepended before-action, whose first act is the entry check. Admission and the
  # producer run there, in the caller's process; `run/3` never receives the values.
  # Completion runs in the after-action, which reads `inv` from the entry.
  defp install_delivery(input, protection, names, context) do
    {input, cell} = AshOnetime.Delivery.put_cell(input)

    input
    |> Ash.ActionInput.before_action(
      fn pending ->
        with {:ok, handle} <- AshOnetime.Delivery.claim(pending, cell, names),
             %Ash.ActionInput{} = admitted <- reserve(pending, protection, context, handle),
             :ok <- produce(admitted, handle, protection, context) do
          admitted
        end
      end,
      prepend?: true
    )
    |> Ash.ActionInput.after_action(fn final_input, result ->
      final_input
      |> complete(result)
      |> complete_delivery(final_input)
    end)
  end

  defp produce(input, handle, protection, context) do
    # rule:delivery-replay-produce-generic
    case AshOnetime.Admission.state(input) do
      {:ok, %{class: :execute}} ->
        # -- end-rule:delivery-replay-produce-generic
        AshOnetime.Delivery.produce(
          handle,
          protection.produce,
          input,
          AshOnetime.Admission.trusted_context(context)
        )

      {:ok, _state} ->
        :ok

      :error ->
        {:error, AshOnetime.Admission.unavailable_error()}
    end
  end

  defp complete_delivery({:error, _error} = error, _input), do: error

  defp complete_delivery(completed, input) do
    with {:ok, %{delivery_source: source} = state} when not is_nil(source) <-
           AshOnetime.Admission.state(input),
         :ok <- AshOnetime.Delivery.complete_current(input, state) do
      completed
    else
      _other -> {:error, AshOnetime.Delivery.lost()}
    end
  end

  @impl Ash.Resource.Actions.Implementation
  def run(input, opts, context) do
    case AshOnetime.Admission.state(input) do
      # rule:action-replay
      # rule:replay-execution
      {:ok, %{class: class}} when class in [:execute, :external_execute, :nonce, :untracked] ->
        # rule:pc_context_copy_admitted
        # rule:pc_context_copy_cell
        # rule:pc_context_copy_ref
        run_original(input, Keyword.get(opts, :original), context)

      # -- end-rule:pc_context_copy_admitted
      # -- end-rule:pc_context_copy_cell
      # -- end-rule:pc_context_copy_ref
      {:ok, %{class: :replay, replayed: replayed}} ->
        if is_nil(input.action.returns), do: :ok, else: {:ok, replayed}

      _other ->
        {:error, AshOnetime.Admission.unavailable_error()}
    end
  end

  defp reserve(input, protection, context, delivery) do
    trusted = AshOnetime.Admission.trusted_context(context)

    reservation = AshOnetime.Admission.dispatch_reservation(input, protection, trusted, delivery)

    case reservation do
      {:execute, state} -> AshOnetime.Admission.put_state(input, state)
      {:execute, prepared, state} -> AshOnetime.Admission.put_state(prepared, state)
      {:execute_untracked, state} -> AshOnetime.Admission.put_state(input, state)
      # rule:marker-propagation
      {:replay, _decoded, state} -> AshOnetime.Admission.put_replay(input, state)
      {:error, error} -> {:error, error}
    end
  end

  defp complete(input, result) do
    case AshOnetime.Admission.state(input) do
      {:ok, %{class: :replay} = state} ->
        # ActionInput has no relationship field, but caller code can add map keys.
        # rule:generic-replay-relationship-backstop
        if Map.get(input, :relationships, %{}) == %{} do
          after_result(input, AshOnetime.Admission.stamp_replay(state, result))
        else
          error =
            AshOnetime.Error.new(
              :replay_relationship_change,
              "relationship changes cannot run on a replay"
            )

          Ash.DataLayer.rollback(input.resource, error)
        end

      {:ok, state} ->
        persisted_result = if is_nil(input.action.returns), do: :ok, else: result

        # rule:completion
        case AshOnetime.Admission.complete(state, persisted_result) do
          {:ok, normalized} ->
            after_result(input, AshOnetime.Admission.stamp_replay(state, normalized))

          {:error, error} ->
            {:error, error}
        end

      :error ->
        {:error, AshOnetime.Admission.unavailable_error()}
    end
  end

  defp after_result(%{action: %{returns: nil}}, _result), do: :ok
  defp after_result(_input, result), do: {:ok, result}

  # Ash reads this setting at compile time, so the dispatch is chosen at compile time too.
  if @infer_generic_action_reactors? do
    alias Ash.Resource.Actions.RunReactor

    defp run_original(input, {module, original_opts}, context)
         when is_atom(module) and is_list(original_opts) and module != __MODULE__ do
      if RunReactor.reactor?(module) do
        RunReactor.run(input, Keyword.put(original_opts, :reactor, module), context)
      else
        Implementation.run(module, input, original_opts, context)
      end
    end
  else
    defp run_original(input, {module, original_opts}, context)
         when is_atom(module) and is_list(original_opts) and module != __MODULE__ do
      Implementation.run(module, input, original_opts, context)
    end
  end

  defp run_original(_input, _original, _context),
    do: {:error, AshOnetime.Admission.unavailable_error()}
end
