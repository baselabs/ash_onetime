# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.PhoenixDocumentationTest do
  use ExUnit.Case, async: false

  alias AshOnetime.Error

  @phoenix_guide "documentation/how-to/phoenix.md"
  @errors_guide "documentation/reference/errors.md"

  @tag documentation_fallback_mutation: true
  test "introductory error examples handle every documented code without losing errors" do
    documented = documented_statuses!()

    examples =
      for path <- fallback_guides(),
          [source] <-
            Regex.scan(
              ~r/case AshOnetime\.Error\.code\(error\) do\n.*?\n    end/s,
              File.read!(path),
              capture: :first
            ) do
        {path, Code.string_to_quoted!(source)}
      end

    assert length(examples) == 4

    for {path, quoted} <- examples,
        code <- Map.keys(documented) ++ [:unknown_code] do
      error = Ash.Error.to_ash_error([Error.new(code, "internal diagnostic")])

      evaluated =
        try do
          {:ok, Code.eval_quoted(quoted, [error: error], file: path)}
        rescue
          exception -> {:error, exception}
        end

      assert {:ok, {result, _binding}} = evaluated

      case result do
        {:error, returned} ->
          assert returned == error

        {status, public_message} ->
          assert status_number!(status) in Map.fetch!(documented, code)
          assert is_binary(public_message)
          refute public_message =~ "internal diagnostic"
      end
    end
  end

  test "the shared guide helper maps every documented code and sanitizes wrapped errors" do
    helper = compile_guide_helper!()
    documented = documented_statuses!()

    # Known-positive rows prove the table parser sees each status family before its
    # complete output is used to check the guide helper.
    assert documented[:verification_failed] == [401]
    assert documented[:request_in_progress] == [409, 425]
    assert documented[:verification_timeout] == [503]
    assert documented[:store_invariant] == [500]
    assert documented[:checkout_unavailable] == [503]

    for {code, allowed_http_statuses} <- documented do
      actual = helper.status(code) |> status_number!()

      assert actual in allowed_http_statuses,
             "#{inspect(code)} maps to #{actual}, expected one of #{inspect(allowed_http_statuses)}"

      assert helper.public_code(code) == Atom.to_string(code)
    end

    assert helper.status(:request_in_progress) == :conflict
    assert helper.status(:verification_timeout) == :service_unavailable
    assert helper.status(:unknown_code) == :internal_server_error
    assert helper.public_code(:unknown_code) == "internal_error"

    leaf =
      Error.new(
        :key_unusable,
        "provider returned a classified reason",
        %{reason: "classified-provider-reason"}
      )

    wrapped = Ash.Error.to_ash_error([leaf, Error.new(:nonce_already_used, "other")])
    code = Error.code(wrapped)

    response = %{
      status: helper.status(code),
      body: %{errors: %{code: helper.public_code(code)}}
    }

    assert response == %{
             status: :unprocessable_entity,
             body: %{errors: %{code: "key_unusable"}}
           }

    rendered = inspect(response)
    refute rendered =~ "classified-provider-reason"
    refute rendered =~ "provider returned a classified reason"
  end

  test "the error guide records the class of each documented package code" do
    rows =
      Regex.scan(
        ~r/^\| `:(\w+)` \| [^|]+ \| `:(\w+)` \|/m,
        File.read!(@errors_guide)
      )

    assert length(rows) == map_size(documented_statuses!())

    for [_row, code, class] <- rows do
      error = Error.new(String.to_atom(code), "fixed message")
      assert Atom.to_string(error.class) == class
    end
  end

  defp compile_guide_helper! do
    source = File.read!(@phoenix_guide)

    case Regex.run(
           ~r/<!-- onetime-errors-helper:start -->\s*```elixir\s*(.*?)\s*```\s*<!-- onetime-errors-helper:end -->/s,
           source,
           capture: :all_but_first
         ) do
      [helper_source] ->
        [{module, _bytecode}] = Code.compile_string(helper_source, @phoenix_guide)
        module

      nil ->
        flunk("#{@phoenix_guide} must contain the marked shared error helper")
    end
  end

  defp documented_statuses! do
    source = File.read!(@errors_guide)
    table_rows = Regex.scan(~r/^\| `:([a-z0-9_]+)` \| ([^|]+) \|/m, source)

    rows =
      table_rows
      |> Map.new(fn [_row, code, statuses] ->
        numbers =
          statuses
          |> then(&Regex.scan(~r/\d{3}/, &1))
          |> List.flatten()
          |> Enum.map(&String.to_integer/1)

        {String.to_atom(code), numbers}
      end)

    assert map_size(rows) > 0, "known-positive Error-table parser returned no rows"
    assert map_size(rows) == length(table_rows), "Error tables contain duplicate code rows"
    rows
  end

  defp status_number!(:bad_request), do: 400
  defp status_number!(:unauthorized), do: 401
  defp status_number!(:not_found), do: 404
  defp status_number!(:conflict), do: 409
  defp status_number!(:gone), do: 410
  defp status_number!(:unprocessable_entity), do: 422
  defp status_number!(:internal_server_error), do: 500
  defp status_number!(:service_unavailable), do: 503

  defp fallback_guides do
    [
      @errors_guide,
      "documentation/tutorials/get-started-with-ash-onetime.md",
      "documentation/how-to/payment-idempotency.md",
      "documentation/how-to/single-use-redemption-links.md"
    ]
  end
end
