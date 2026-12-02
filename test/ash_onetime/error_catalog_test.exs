# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.ErrorCatalogTest do
  use ExUnit.Case, async: true

  alias AshOnetime.Error.Catalog

  # The dynamic sites forward only these closed sources. Pin the count as well
  # as the argument so a new constructor must name its source.
  @dynamic %{
    {"admission.ex", "reason || :store_failure"} => {1, :store_reasons},
    {"callback.ex", "code"} => {1, :callback_codes},
    {"changes/release_hold.ex", "reason"} => {2, :store_reasons},
    {"codec.ex", "error_code(phase)"} =>
      {1, [:response_payload_invalid, :response_value_invalid]},
    {"maintenance.ex", "reason"} => {1, :store_reasons},
    {"recovery.ex", "reason || :store_failure"} => {1, :store_reasons},
    {"token.ex", "error_code"} =>
      {10,
       [
         :clock_fault,
         :invalid_expires_at,
         :invalid_issued_at,
         :invalid_key_id,
         :invalid_namespace
       ]},
    {"transaction.ex", "reason"} => {1, :store_reasons}
  }

  test "production constructors, store reasons and the reference agree with the closed catalog" do
    constructors =
      for path <- Path.wildcard("lib/**/*.ex"),
          argument <- first_arguments(path),
          do: {Path.relative_to(path, "lib/ash_onetime"), argument}

    {literals, dynamic} = Enum.split_with(constructors, fn {_, argument} -> is_atom(argument) end)
    counts = Enum.frequencies_by(dynamic, fn {path, ast} -> {path, Macro.to_string(ast)} end)
    assert counts == Map.new(@dynamic, fn {key, {count, _values}} -> {key, count} end)

    store_reasons =
      "lib/ash_onetime/store/result.ex"
      |> File.read!()
      |> then(&Regex.run(~r/@type reason ::\s+(.*?)\s+@type t ::/s, &1, capture: :all_but_first))
      |> hd()
      |> then(&Regex.scan(~r/:([a-z_]+)/, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.map(&String.to_atom/1)

    callback_codes =
      "lib/ash_onetime/callback.ex"
      |> File.read!()
      |> then(&Regex.run(~r/@messages %{(.*?)\n  }/s, &1, capture: :all_but_first))
      |> hd()
      |> then(&Regex.scan(~r/^    ([a-z_]+):/m, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.map(&String.to_atom/1)

    dynamic_codes =
      Enum.flat_map(@dynamic, fn
        {_site, {_count, :store_reasons}} -> store_reasons
        {_site, {_count, :callback_codes}} -> callback_codes
        {_site, {_count, explicit}} -> explicit
      end)

    codes = Catalog.entries()
    assert Enum.all?(Enum.map(literals, &elem(&1, 1)) ++ dynamic_codes, &Map.has_key?(codes, &1))

    rows =
      Regex.scan(
        ~r/^\| `:(\w+)` \| `:(\w+)` \| (\d{3}) \|/m,
        File.read!("documentation/reference/errors.md"),
        capture: :all_but_first
      )

    assert length(rows) == map_size(codes)

    assert Map.new(rows, fn [code, category, status] ->
             {String.to_atom(code), {String.to_atom(category), String.to_integer(status)}}
           end) == codes
  end

  defp first_arguments(path) do
    {_ast, arguments} =
      path
      |> File.read!()
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {{:., _, [{:__aliases__, _, parts}, :new]}, _, [first | _]} = node, acc
        when parts in [[:Error], [:AshOnetime, :Error]] ->
          {node, [first | acc]}

        node, acc ->
          {node, acc}
      end)

    arguments
  end
end
