# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary.Compiled do
  alias AshOnetime.Test.ExitBoundary.ConnectionHistory
  alias AshOnetime.Test.ExitBoundary.Diagnostics
  alias AshOnetime.Test.ExitBoundary.References
  @moduledoc false

  # Keep the installed BEAM and its debug readers on the same source revision
  # while a hosted test exercises a guarded production edit.
  def with_source(source, path, callback) do
    previous = Code.compiler_options(ignore_module_conflict: true, debug_info: true)

    [_, name] = Regex.run(~r/^defmodule ([A-Za-z0-9_.]+) do$/m, source)
    directory = name |> then(&Module.concat([&1])) |> :code.which() |> Path.dirname()

    # Include modules emitted by defimpl/derive, using the compiled source
    # metadata rather than guessing generated module names from the text.
    modules =
      for beam <- Path.wildcard(Path.join(directory, "*.beam")),
          {:ok, {module, chunks}} = :beam_lib.chunks(String.to_charlist(beam), [:compile_info]),
          original_source = chunks[:compile_info][:source],
          original_source != nil,
          Path.expand(List.to_string(original_source)) == Path.expand(path) do
        {module, String.to_charlist(beam), File.read!(beam)}
      end

    try do
      for {module, binary} <- Code.compile_string(source, path) do
        {^module, beam, _original} = List.keyfind(modules, module, 0)
        File.write!(beam, binary)
        {:module, ^module} = :code.load_binary(module, beam, binary)
        :ok = ConnectionHistory.owner_loaded(module)
      end

      callback.()
    after
      try do
        for {module, beam, binary} <- modules do
          File.write!(beam, binary)
          {:module, ^module} = :code.load_binary(module, beam, binary)
          :ok = ConnectionHistory.owner_loaded(module)
          unless File.read!(beam) === binary, do: raise("BEAM restoration failed")
        end
      after
        Code.compiler_options(previous)
      end
    end
  end

  # Native owner mutants are loaded only in memory. Their factory identities
  # must come from those exact object bytes, including their own FunT indices.
  def with_object(module, binary, callback) do
    key = {__MODULE__, :object, module}
    previous = Process.get(key)
    Process.put(key, binary)

    try do
      callback.()
    after
      if is_nil(previous), do: Process.delete(key), else: Process.put(key, previous)
    end
  end

  defp object(module), do: Process.get({__MODULE__, :object, module}, :code.which(module))

  # Alert locations are compile-time literals in OTP's ALERT_REC constructors.
  # Read only that metadata from the installed program, never a checked alert.
  def alert_location(module, function, arity, ordinal) do
    References.memo(
      {:alert_location, module, module.module_info(:md5), function, arity, ordinal},
      fn ->
        {:ok, {^module, chunks}} = :beam_lib.chunks(:code.which(module), [:debug_info])
        {:debug_info_v1, backend, data} = chunks[:debug_info]
        {:ok, forms} = backend.debug_info(:erlang_v1, module, data, [])

        {:function, _, ^function, ^arity, clauses} =
          Enum.find(forms, &match?({:function, _, ^function, ^arity, _}, &1))

        clauses |> alert_locations() |> Enum.fetch!(ordinal) |> :erl_parse.normalise()
      end
    )
  end

  defp alert_locations({:record, _, :alert, fields}) do
    for {:record_field, _, {:atom, _, :where}, location} <- fields, do: location
  end

  defp alert_locations(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> alert_locations()

  defp alert_locations(list) when is_list(list), do: Enum.flat_map(list, &alert_locations/1)
  defp alert_locations(_literal), do: []

  # A binary literal argument of the one such call to callee in function's installed body,
  # read from its debug info: the declared text, never a checked event's copy of it.
  def call_literal(module, {function, arity}, {callee_module, callee, callee_arity}, argument) do
    References.memo(
      {:call_literal, module, module.module_info(:md5), function, arity, callee_module, callee,
       callee_arity, argument},
      fn ->
        {:ok, {^module, chunks}} = :beam_lib.chunks(object(module), [:debug_info])
        {:debug_info_v1, backend, data} = chunks[:debug_info]
        {:ok, forms} = backend.debug_info(:erlang_v1, module, data, [])

        {:function, _, ^function, ^arity, clauses} =
          Enum.find(forms, &match?({:function, _, ^function, ^arity, _}, &1))

        [literal] =
          clauses
          |> remote_calls({callee_module, callee, callee_arity})
          |> Enum.map(&Enum.fetch!(&1, argument))
          |> Enum.filter(&match?({:bin, _, _}, &1))
          |> Enum.map(&:erl_parse.normalise/1)
          |> Enum.uniq()

        literal
      end
    )
  end

  defp remote_calls(
         {:call, _, {:remote, _, {:atom, _, module}, {:atom, _, function}}, arguments} = call,
         {module, function, arity} = target
       )
       when length(arguments) == arity,
       do: [arguments | call |> Tuple.to_list() |> remote_calls(target)]

  defp remote_calls(tuple, target) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> remote_calls(target)

  defp remote_calls(list, target) when is_list(list),
    do: Enum.flat_map(list, &remote_calls(&1, target))

  defp remote_calls(_literal, _target), do: []

  def identity(module, name, arity) do
    References.memo({:compiled_fun, module, module.module_info(:md5), name, arity}, fn ->
      object = object(module)
      {:ok, {^module, chunks}} = :beam_lib.chunks(object, [:atoms, ~c"FunT"])
      atoms = Map.new(chunks[:atoms])
      <<_count::32, entries::binary>> = elem(List.keyfind(chunks, ~c"FunT", 0), 1)

      entries =
        for <<atom::32, total::32, _label::32, index::32, free::32, _uniq::32 <- entries>>,
          do: {Map.fetch!(atoms, atom), total - free, index}

      {^name, ^arity, index} = Enum.find(entries, &match?({^name, ^arity, _}, &1))
      {module, name, arity, module.module_info(:md5), index}
    end)
  end

  # Select the zero-argument native closure by its compiled callee, then read
  # the environment registers supplying that call. No checked fun supplies its
  # expected code identity or environment permutation.
  def native_closure_factory(module, owner, owner_arity, callee, arity) do
    References.memo(
      {:native_closure_factory, module, module.module_info(:md5), owner, owner_arity, callee,
       arity},
      fn ->
        # The installed native program supplies the input permutation. Guarded
        # owner edits may wrap the callee's arguments, while the closure still
        # captures the same source inputs. identity/3 reads the exact active
        # object, including a mutant's own FunT index and code digest.
        {:beam_file, _, _, _, _, functions} = :beam_disasm.file(object(module))
        prefix = "-#{owner}/#{owner_arity}-fun-"
        target = {module, callee, arity}

        [{:function, name, count, _, instructions}] =
          Enum.filter(functions, fn {:function, name, _, _, instructions} ->
            String.starts_with?(Atom.to_string(name), prefix) and
              Enum.any?(instructions, &target_call?(&1, target))
          end)

        registers = Map.new(0..(count - 1), &{{:x, &1}, {:environment, &1}})

        positions =
          for argument <- 0..(arity - 1) do
            [source] =
              capture_arguments(instructions, registers, %{}, target, argument, {name, count})

            [{:environment, position}] = source |> captured_environments() |> Enum.uniq()
            position
          end

        true = Enum.sort(positions) == Enum.to_list(0..(count - 1))
        %{identity: identity(module, name, 0), positions: positions}
      end
    )
  end

  defp captured_environments({:environment, _position} = source), do: [source]

  defp captured_environments({:constructed_tuple, elements}),
    do: Enum.flat_map(elements, &captured_environments/1)

  defp captured_environments(_literal), do: []

  # Read which free register supplies a callee argument. This identifies a
  # closure slot by its compiled call, without guessing a fun number or reading
  # the checked environment to decide where its date belongs.
  def captured_argument(module, function, callee, arity, argument) do
    References.memo(
      {:captured_argument, module, module.module_info(:md5), function, callee, arity, argument},
      fn -> captured_argument_from_beam(module, function, callee, arity, argument) end
    )
  end

  defp captured_argument_from_beam(module, function, callee, arity, argument) do
    {:beam_file, _, _, _, _, functions} = :beam_disasm.file(object(module))

    {:function, ^function, count, _, instructions} =
      Enum.find(functions, &match?({:function, ^function, _, _, _}, &1))

    target = {module, callee, arity}

    if Enum.any?(instructions, &target_call?(&1, target)) do
      registers = Map.new(0..(count - 1), &{{:x, &1}, {:environment, &1}})

      labels =
        instructions
        |> Enum.with_index()
        |> Enum.flat_map(fn
          {{:label, label}, index} -> [{label, Enum.drop(instructions, index + 1)}]
          _ -> []
        end)
        |> Map.new()

      captured =
        capture_arguments(instructions, registers, labels, target, argument, {function, count})

      case Enum.uniq(captured) do
        [{:environment, index}] ->
          {:ok, index}

        other ->
          raise "callee argument is not a captured origin: #{Diagnostics.render({target, argument, other})}"
      end
    else
      :not_called
    end
  end

  defp target_call?({tag, arity, actual}, target)
       when tag in [:call, :call_only] and arity == elem(target, 2), do: actual == target

  defp target_call?({:call_last, arity, actual, _}, target)
       when arity == elem(target, 2), do: actual == target

  defp target_call?(_, _), do: false

  defp capture_arguments(instructions, registers, labels, target, argument, {function, count}) do
    capture_path(instructions, registers, labels, target, argument, %{})
  rescue
    error ->
      {module, _, _} = target

      IO.puts(
        "COMPILED_CAPTURE_FAILURE: " <>
          Diagnostics.render(
            %{
              function: {module, function, count},
              callee: target,
              code: Enum.map(instructions, &Diagnostics.safe/1)
            },
            pretty: true,
            limit: :infinity
          )
      )

      reraise error, __STACKTRACE__
  end

  defp capture_path([{tag, arity, actual} | _], regs, _labels, target, argument, _seen)
       when tag in [:call, :call_only] and actual == target and arity == elem(target, 2),
       do: [Map.fetch!(regs, {:x, argument})]

  defp capture_path([{:call_last, arity, actual, _} | _], regs, _labels, target, argument, _seen)
       when actual == target and arity == elem(target, 2),
       do: [Map.fetch!(regs, {:x, argument})]

  defp capture_path([{:jump, {:f, label}} | _], regs, labels, target, argument, seen),
    do: capture_branch(label, regs, labels, target, argument, seen)

  defp capture_path(
         [{:select_val, _, {:f, fallback}, {:list, choices}} | _],
         regs,
         labels,
         target,
         argument,
         seen
       ) do
    destinations = [
      fallback | Enum.map(Enum.chunk_every(choices, 2), fn [_value, {:f, label}] -> label end)
    ]

    Enum.flat_map(Enum.uniq(destinations), fn label ->
      capture_branch(label, regs, labels, target, argument, seen)
    end)
  end

  defp capture_path([{:test, _, {:f, label}, _} | rest], regs, labels, target, argument, seen),
    do:
      capture_path(rest, regs, labels, target, argument, seen) ++
        capture_branch(label, regs, labels, target, argument, seen)

  defp capture_path(
         [{:test, :has_map_fields, {:f, label}, _, _} | rest],
         regs,
         labels,
         target,
         argument,
         seen
       ),
       do:
         capture_path(rest, regs, labels, target, argument, seen) ++
           capture_branch(label, regs, labels, target, argument, seen)

  defp capture_path(
         [{:get_map_elements, {:f, label}, _, _} = instruction | rest],
         regs,
         labels,
         target,
         argument,
         seen
       ),
       do:
         capture_path(rest, capture_step(instruction, regs), labels, target, argument, seen) ++
           capture_branch(label, regs, labels, target, argument, seen)

  defp capture_path([:return | _], _, _, _, _, _), do: []

  defp capture_path([{tag, _} | _], _, _, _, _, _)
       when tag in [:case_end, :badmatch, :badrecord], do: []

  defp capture_path([{tag, _, _} | _], _, _, _, _, _)
       when tag in [:call_only, :call_ext_only], do: []

  defp capture_path([{tag, _, _, _} | _], _, _, _, _, _)
       when tag in [:call_last, :call_ext_last], do: []

  defp capture_path([instruction | rest], regs, labels, target, argument, seen),
    do: capture_path(rest, capture_step(instruction, regs), labels, target, argument, seen)

  defp capture_path([], _, _, _, _, _), do: []

  defp capture_branch(0, _, _, _, _, _), do: []

  defp capture_branch(label, regs, labels, target, argument, seen) do
    if Map.has_key?(seen, label), do: raise("cyclic captured-origin control flow")

    capture_path(
      Map.fetch!(labels, label),
      regs,
      labels,
      target,
      argument,
      Map.put(seen, label, true)
    )
  end

  defp capture_step({:move, from, to}, regs),
    do: Map.put(regs, register(to), Map.get(regs, register(from), :not_environment))

  defp capture_step({:swap, a, b}, regs) do
    a = register(a)
    b = register(b)
    regs |> Map.put(a, Map.fetch!(regs, b)) |> Map.put(b, Map.fetch!(regs, a))
  end

  defp capture_step({:get_map_elements, _, _, {:list, destinations}}, regs) do
    for [_key, to] <- Enum.chunk_every(destinations, 2), reduce: regs do
      acc -> Map.put(acc, register(to), :not_environment)
    end
  end

  defp capture_step({:bif, _, _, _, to}, regs),
    do: Map.put(regs, register(to), :not_environment)

  defp capture_step({:gc_bif, _, _, _, _, to}, regs),
    do: Map.put(regs, register(to), :not_environment)

  defp capture_step({:get_tuple_element, _, _, to}, regs),
    do: Map.put(regs, register(to), :not_environment)

  defp capture_step({:put_tuple2, to, {:list, elements}}, regs) do
    sources = Enum.map(elements, &Map.get(regs, register(&1), :not_environment))
    Map.put(regs, register(to), {:constructed_tuple, sources})
  end

  defp capture_step({:trim, count, remaining}, regs) do
    regs
    |> Enum.flat_map(fn
      {{:y, index}, value} when index >= count and index < count + remaining ->
        [{{:y, index - count}, value}]

      {{:y, _}, _} ->
        []

      entry ->
        [entry]
    end)
    |> Map.new()
  end

  defp capture_step({:init, to}, regs),
    do: Map.put(regs, register(to), :not_environment)

  defp capture_step({:init_yregs, {:list, destinations}}, regs),
    do: Enum.reduce(destinations, regs, &Map.put(&2, register(&1), :not_environment))

  # A native call clobbers X registers; only saved Y registers survive it.
  defp capture_step({tag, _, _}, regs) when tag in [:call, :call_ext],
    do:
      regs
      |> Map.reject(fn {{kind, _}, _} -> kind == :x end)
      |> Map.put({:x, 0}, :not_environment)

  defp capture_step({tag, _}, regs) when tag in [:line, :label, :deallocate], do: regs
  defp capture_step({:func_info, _, _, _}, regs), do: regs
  defp capture_step({:test, _, _, _}, regs), do: regs
  defp capture_step({:test, :has_map_fields, _, _, _}, regs), do: regs

  defp capture_step({tag, _, _}, regs) when tag in [:allocate, :allocate_zero, :test_heap],
    do: regs

  defp capture_step({tag, _, _, _}, regs) when tag in [:allocate_heap, :allocate_heap_zero],
    do: regs

  defp capture_step(instruction, _),
    do: raise("undeclared captured-origin instruction: #{Diagnostics.render(instruction)}")

  defp register({:tr, register, _type}), do: register(register)
  defp register(register), do: register

  # Symbolically execute the compiled closure's register permutation. The source
  # values are the declared callee arguments, never the checked fun's environment.
  def closure_environment(module, function, arity, callee, inputs) do
    permutation =
      References.memo(
        {:compiled_environment, module, module.module_info(:md5), function, arity, callee},
        fn ->
          {:beam_file, _, _, _, _, functions} = :beam_disasm.file(object(module))
          name = String.to_existing_atom("-#{function}/#{arity}-fun-0-")

          {:function, ^name, count, _, instructions} =
            Enum.find(functions, &match?({:function, ^name, _, _, _}, &1))

          registers = Map.new(0..(count - 1), &{{:x, &1}, &1})

          registers =
            Enum.reduce_while(instructions, registers, fn
              {:swap, a, b}, regs ->
                {:cont,
                 regs |> Map.put(a, Map.fetch!(regs, b)) |> Map.put(b, Map.fetch!(regs, a))}

              {:move, from, to}, regs ->
                {:cont, Map.put(regs, to, Map.fetch!(regs, from))}

              {:call_only, ^count, {^module, ^callee, ^count}}, regs ->
                {:halt, regs}

              {tag, _}, regs when tag in [:line, :label] ->
                {:cont, regs}

              {:func_info, _, _, _}, regs ->
                {:cont, regs}

              instruction, _ ->
                raise "undeclared closure instruction: #{Diagnostics.render(instruction)}"
            end)

          for n <- 0..(count - 1), do: Map.fetch!(registers, {:x, n})
        end
      )

    permutation |> Enum.zip(inputs) |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end
end
