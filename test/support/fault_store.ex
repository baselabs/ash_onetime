# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.FaultStore do
  @moduledoc false

  alias AshOnetime.Store.Postgres

  @behaviour AshOnetime.Store

  @result_key {__MODULE__, :result}
  @handler_key {__MODULE__, :handler}

  def put_result(result), do: Process.put(@result_key, result)
  def put_handler(handler) when is_function(handler, 2), do: Process.put(@handler_key, handler)

  def reset do
    Process.delete(@result_key)
    Process.delete(@handler_key)
    :ok
  end

  @impl AshOnetime.Store
  def claim(target, request), do: result!(:claim, [target, request])

  @impl AshOnetime.Store
  def claim_committed(target, request, options \\ []),
    do: result!(:claim_committed, [target, request, options])

  @impl AshOnetime.Store
  def lock_for_effect(target, claim, options),
    do: result!(:lock_for_effect, [target, claim, options])

  @impl AshOnetime.Store
  def complete(target, claim, codec, digest, payload),
    do: result!(:complete, [target, claim, codec, digest, payload])

  @impl AshOnetime.Store
  def complete_external(target, claim, codec, digest, payload),
    do: result!(:complete_external, [target, claim, codec, digest, payload])

  @impl AshOnetime.Store
  def complete(target, claim, codec, digest, payload, nil),
    do: complete(target, claim, codec, digest, payload)

  def complete(target, claim, codec, digest, payload, reference),
    do: result!(:complete, [target, claim, codec, digest, payload, reference])

  @impl AshOnetime.Store
  def complete_external(target, claim, codec, digest, payload, nil),
    do: complete_external(target, claim, codec, digest, payload)

  def complete_external(target, claim, codec, digest, payload, reference),
    do: result!(:complete_external, [target, claim, codec, digest, payload, reference])

  @impl AshOnetime.Store
  def complete_external(target, claim, codec, digest, payload, reference, _options),
    do: complete_external(target, claim, codec, digest, payload, reference)

  @impl AshOnetime.Store
  def record_outcome_committed(target, claim, outcome, options),
    do: Postgres.record_outcome_committed(target, claim, outcome, options)

  @impl AshOnetime.Store
  def load(target, claim, options), do: result!(:load, [target, claim, options])

  defp result!(operation, arguments) do
    case Process.get(@handler_key) do
      handler when is_function(handler, 2) -> handler.(operation, arguments)
      _other -> Process.get(@result_key) || raise("fault store result is not configured")
    end
  end
end
