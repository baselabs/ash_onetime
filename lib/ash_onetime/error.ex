# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Error do
  @moduledoc """
  Typed failure returned by AshOnetime boundary modules.

  `AshOnetime.Error` is a [Splode](https://hexdocs.pm/splode) error of class `:invalid`,
  so Ash recognizes it and preserves it through the action pipeline instead of wrapping it
  as an unknown error. The typed `:code` therefore reaches the caller inside
  `Ash.Error.Invalid{errors: [%AshOnetime.Error{code: ...}]}`, where it can drive HTTP
  status mapping (`AshOnetime.Error.code/1`) — see `documentation/errors.md` for the
  code→HTTP table.

  `:replay_relationship_change` refuses relationship changes that reach completion on a
  replay. Its fixed message is "relationship changes cannot run on a replay", its details
  are empty, and the action's transaction is explicitly rolled back.
  """

  alias AshOnetime.Error.Catalog

  @strict Application.compile_env(:ash_onetime, :strict_error_catalog, false)

  # rule:error-splode-membership
  use Splode.Error, class: :invalid, fields: [:code, :message, :details]

  # Splode's generated defexception gives the user fields no defaults, so a direct
  # `exception/1` / `raise` would yield `details: nil`, violating the @type below. The
  # sanctioned constructor is `new/3` (which guards and defaults `details`), but `exception/1`
  # is the path Splode/Ash use when wrapping; restore the `details: %{}` default there so
  # the public struct contract holds regardless of construction path.
  @type t :: %__MODULE__{
          code: atom(),
          message: String.t(),
          details: map()
        }

  @impl true
  def exception(opts) do
    opts = Keyword.put_new(opts, :details, %{})
    super(opts)
  end

  @spec new(atom(), String.t(), map()) :: t()
  def new(code, message, details \\ %{})
      when is_atom(code) and is_binary(message) and is_map(details) do
    case Catalog.category(code) do
      nil -> unknown_code(code)
      _ -> %__MODULE__{code: code, message: message, details: details}
    end
  end

  if @strict do
    defp unknown_code(code),
      do: raise(ArgumentError, "unknown AshOnetime error code #{inspect(code)}")
  else
    defp unknown_code(_code) do
      %__MODULE__{
        code: :store_invariant,
        message: "an internal error code is invalid",
        details: %{}
      }
    end
  end

  @doc """
  Returns the catalog category for an error or a code. Unknown codes return nil.

  A category describes the outcome. The specific code determines whether to retry.
  """
  @spec category(t() | atom() | term()) ::
          :invalid | :rejected | :conflict | :unavailable | :timeout | :failure | nil
  def category(code) when is_atom(code), do: Catalog.category(code)
  def category(error), do: error |> code() |> Catalog.category()

  @doc "Returns the catalog HTTP status for an error or code, or nil for an unknown code."
  @spec http_status(t() | atom() | term()) :: pos_integer() | nil
  def http_status(code) when is_atom(code) do
    case Catalog.entries() do
      %{^code => {_category, status}} -> status
      _ -> nil
    end
  end

  def http_status(error), do: error |> code() |> http_status()

  @doc """
  Returns the typed `:code` from an `AshOnetime.Error`, or the single leaf
  `AshOnetime.Error` inside an `Ash.Error.Invalid`/`Ash.Error.Unknown` class wrapper.

  Returns `nil` for any other value (including exceptions that are not `AshOnetime.Error`
  and class wrappers carrying no `AshOnetime.Error` leaf), so a caller can distinguish
  "ash_onetime rejected this with a known code" from "some other error occurred" without
  pattern-matching the wrapper shape.
  """
  @spec code(t() | Exception.t() | term()) :: atom() | nil
  def code(%__MODULE__{code: code}), do: code

  def code(%{errors: errors}) when is_list(errors) do
    case Enum.find(errors, &match?(%__MODULE__{}, &1)) do
      %__MODULE__{code: code} -> code
      nil -> nil
    end
  end

  def code(_other), do: nil

  @impl true
  def message(%__MODULE__{message: message}) do
    message
  end
end
