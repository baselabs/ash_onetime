# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Test.ExitBoundary do
  @moduledoc false

  # §2.7.8, one observed run. `observe/3` spawns the caller (the root), has it prepare
  # everything the run must not observe (its repository, the planted canaries, the
  # subject), arms the collector on it, releases it, and returns the result the root saw,
  # its residue count and the drained snapshot, annotated.
  #
  # Every module of every loaded application is loaded before the collector starts, so a
  # module loaded during the run is one the run itself caused (E18), not one a dependency
  # happened to load lazily (a query builder's first use, a protocol's implementation).

  alias AshOnetime.Test.ExitBoundary.{
    Capture,
    Collector,
    Comparator,
    ConnectionTls,
    ConnectionTypes,
    Diagnostics,
    Root
  }

  @deadline 10_000

  def deadline, do: @deadline

  defmodule Run do
    @moduledoc false
    # `result` is what the boundary function returned to the root; `residue` the count of
    # delivery entries left in the root's dictionary; `events` the annotated snapshot;
    # `snapshot` the raw drained snapshot (its ledger and its process set).
    defstruct [
      :result,
      :residue,
      :events,
      :snapshot,
      :fixture,
      :backtrace_depth,
      :pattern_probe,
      :initial_state,
      :tls_bindings
    ]
  end

  @doc """
  Observes one run. `setup` runs in the root before arming and returns the state
  `invoke` receives; `invoke` is the run. `spec` names the host modules (`:host`, the
  producer or the external effect) and the package callback modules (`:callbacks`).
  """
  def observe(setup, invoke, spec) when is_function(setup, 0) and is_function(invoke, 1) do
    preload!(spec)
    test = self()
    control = make_ref()
    depth = :erlang.system_flag(:backtrace_depth, 64)
    {root, monitor} = spawn_monitor(fn -> Root.start(test) end)

    try do
      preexisting = Map.get(spec, :preexisting, fn _state -> [] end)
      message = {:setup, test, setup, invoke, control, preexisting}
      step(spec, :capture_send, fn -> send(root, message) end)

      {initial_state, preexisting} =
        step(spec, :capture_ready, fn -> await_ready(root, monitor) end)

      tls = step(spec, :capture_services, fn -> ConnectionTls.pooled_services() end)

      services =
        step(spec, :capture_services, fn ->
          Map.merge(tls.services, observation_services(spec, initial_state))
        end)

      service_frames =
        Enum.flat_map(services, fn
          {_name, %{callback: callback}} -> Collector.service_callbacks(callback)
          {_name, callback} -> Collector.service_callbacks(callback)
        end)

      spec = Map.update(spec, :frames, service_frames, &(&1 ++ service_frames))

      frames =
        Capture.frames(spec.host, spec.callbacks) ++
          Map.fetch!(spec, :frames)

      probe = pattern_probe(spec, frames, services, root, preexisting)

      collector =
        step(spec, :capture_collector, fn -> start_collector(spec, frames, services) end)

      :ok = Collector.arm(collector, root, preexisting)
      {result, :post_drain} = step(spec, :capture_run, fn -> await_result(root, monitor) end)

      case step(spec, :capture_drain, fn -> Collector.snapshot(collector, @deadline) end) do
        {:ok, snapshot} ->
          events = step(spec, :capture_annotate, fn -> Capture.annotate(snapshot, spec) end)
          pattern_probe = probe_events(probe, spec)

          %Run{
            result: result,
            residue: snapshot.residue,
            backtrace_depth: 64,
            events: events,
            snapshot: snapshot,
            pattern_probe: pattern_probe,
            initial_state: initial_state,
            tls_bindings: Enum.map(tls.bindings, &ConnectionTls.freeze_debug(events, &1)),
            fixture: %{control: control, observer: test, collector: collector}
          }

        {:error, reason} ->
          collector_failure(reason)
      end
    after
      Process.demonitor(monitor, [:flush])
      Process.exit(root, :kill)
      :erlang.system_flag(:backtrace_depth, depth)
    end
  end

  # U10 attaches both native patterns before releasing the same root. The
  # passive session drains its own fences after the controlling session has
  # stopped the root; it never participates in the application's execution.
  defp pattern_probe(spec, frames, services, root, preexisting) do
    if Map.get(spec, :compare_pure?, false) do
      probe =
        Collector.start(frames, @deadline,
          include_pure?: true,
          passive?: true,
          services: services
        )

      :ok = Collector.arm(probe, root, preexisting)
      probe
    end
  end

  defp probe_events(nil, _spec), do: nil

  defp probe_events(probe, spec) do
    case Collector.snapshot(probe, @deadline) do
      {:ok, captured} ->
        Capture.annotate(captured, spec)

      {:error, reason} ->
        raise "U10 pattern probe did not drain: #{Diagnostics.render(reason)}"
    end
  end

  # A capture in a shared session reports where its time goes; the session's
  # release of the previous capture is part of the next one's `collector` step.
  defp step(%{session: _session}, phase, callback), do: Comparator.timed(phase, callback)
  defp step(_spec, _phase, callback), do: callback.()

  defp start_collector(spec, frames, services) do
    case Map.get(spec, :session) do
      nil ->
        Collector.start(frames, @deadline,
          include_pure?: Map.get(spec, :include_pure?, false),
          services: services
        )

      # The shared session adds the frames it does not already trace.
      session ->
        Collector.start_run(session, frames, services: services)
    end
  end

  defp observation_services(spec, initial_state) do
    declared =
      case Map.get(spec, :services, %{}) do
        factory when is_function(factory, 1) -> factory.(initial_state)
        services -> services
      end

    Map.merge(ConnectionTypes.services(), declared)
    |> Map.put_new(Postgrex.Parameters, {Postgrex.Parameters, :handle_call, 3})
    |> Map.put_new(Postgrex.TypeSupervisor, {DynamicSupervisor, :handle_call, 3})
  end

  defp collector_failure(reason) do
    raise ExUnit.AssertionError,
      message: "the run did not reach the terminal boundary: #{Diagnostics.render(reason)}"
  end

  defp await_ready(root, monitor) do
    receive do
      {:root_ready, ^root, state, preexisting} ->
        {state, preexisting}

      {:DOWN, ^monitor, :process, ^root, reason} ->
        raise "the root stopped in setup: #{class(reason)}"
    after
      @deadline -> raise "the root did not finish its setup"
    end
  end

  defp await_result(root, monitor) do
    receive do
      {:result, ^root, result, residue} ->
        {result, residue}

      {:DOWN, ^monitor, :process, ^root, reason} ->
        raise "the root stopped in the run: #{class(reason)}"
    after
      @deadline ->
        raise "the run did not return"
    end
  end

  # An exit reason names its class, never its terms.
  defp class({%{__struct__: struct}, _stack}), do: inspect(struct)
  defp class(reason) when is_atom(reason), do: inspect(reason)
  defp class(reason) when is_tuple(reason), do: "tuple/#{tuple_size(reason)}"
  defp class(_reason), do: "term"

  # Every module the run may call is loaded before tracing starts: the package, Ash and
  # its data layer, the test's support modules, and the host modules.
  defp preload!(spec) do
    applications = Application.loaded_applications()
    key = {__MODULE__, :preloaded, applications}

    unless Process.get(key) do
      for {app, _description, _version} <- applications,
          {:ok, modules} <- [:application.get_key(app, :modules)],
          module <- modules do
        Code.ensure_loaded(module)
      end

      Process.put(key, true)
    end

    for module <- spec.host ++ spec.callbacks, do: Code.ensure_loaded!(module)
    :ok
  end
end
