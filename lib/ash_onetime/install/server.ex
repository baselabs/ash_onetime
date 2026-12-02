# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Install.Server do
  @moduledoc false

  use GenServer

  alias AshOnetime.{Error, Install, Maintenance}
  alias AshOnetime.Maintenance.{Deadline, Status}
  alias AshOnetime.Store.Postgres

  @registry AshOnetime.Install.Registry

  def start_link(install) do
    if Install.enforced?() do
      with {:ok, repo} <- Install.repo(install) do
        GenServer.start_link(__MODULE__, {install, repo, repo.get_dynamic_repo()}, name: install)
      end
    else
      :ignore
    end
  end

  def refresh(install) do
    if is_atom(install) and Process.whereis(install) do
      GenServer.call(install, :refresh, :infinity)
    else
      {:error, Error.new(:maintenance_undeclared, "maintenance install is not registered")}
    end
  end

  def admit(%{install: nil}), do: {:error, :maintenance_undeclared}

  def admit(target) do
    instance = GenServer.whereis(target.dynamic_repo)
    key = {target.repo_module, instance, target.prefix}

    registrations =
      if is_pid(instance) and Process.alive?(instance), do: Registry.lookup(@registry, key), else: []

    case registrations do
      [{pid, {install, verdict}}] ->
        cond do
          install != target.install -> {:error, :install_mismatch}
          not Process.alive?(pid) -> {:error, :maintenance_undeclared}
          verdict.expires_at <= System.monotonic_time(:millisecond) -> {:error, :maintenance_unverified}
          :maintenance_unverified in verdict.reasons -> {:error, :maintenance_unverified}
          verdict.refused? -> {:error, :maintenance_overdue}
          true -> :ok
        end

      [] ->
        if is_atom(target.install) and Process.whereis(target.install),
          do: {:error, :install_mismatch},
          else: {:error, :maintenance_undeclared}
    end
  end

  @impl GenServer
  def init({install, repo, dynamic_repo}) do
    state = %{
      install: install,
      repo: repo,
      dynamic_repo: dynamic_repo,
      instance: GenServer.whereis(dynamic_repo),
      interval: Status.refresh_interval(Install.settings(install)),
      schemas: [],
      timer: nil
    }

    with :ok <- verify_oban(install),
         {:ok, state} <- read_and_register(state) do
      {:ok, schedule(state)}
    else
      {:error, error} -> {:stop, error}
    end
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    {reply, state} = refresh_state(state)
    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info({:refresh, tick}, %{timer: {_ref, tick}} = state) do
    {_reply, state} = refresh_state(%{state | timer: nil})
    {:noreply, state}
  end

  def handle_info({:refresh, _old_tick}, state), do: {:noreply, state}

  defp refresh_state(state) do
    case read_and_register(state) do
      {:ok, updated} -> {:ok, schedule(updated)}
      {:error, error} -> {{:error, error}, schedule(state)}
    end
  end

  defp read_and_register(previous_state) do
    %{repo: repo, install: install, dynamic_repo: dynamic_repo} = previous_state

    with {:ok, instance} <- running_instance(repo, dynamic_repo),
         {:ok, deadline} <- Deadline.new([]),
         {:ok, prefixes} <- Install.prefixes(install),
         {:ok, maintainer, readers} <- Install.roles(install),
         state = registration_state(previous_state, instance),
         :ok <- check_conflicts(prefixes, state),
         {:ok, status} <- read_status(state, repo, prefixes, deadline, {maintainer, readers}),
         schemas = retain_verified_schemas(status.schemas, state.schemas),
         :ok <- register(schemas, state) do
      if instance != previous_state.instance do
        for schema <- previous_state.schemas,
            do: Registry.unregister(@registry, key(previous_state, schema.prefix))
      end

      {:ok, %{state | schemas: schemas}}
    end
  end

  defp retain_verified_schemas(observed, previous) do
    now = System.monotonic_time(:millisecond)
    cached = Map.new(previous, &{&1.prefix, &1})

    Enum.map(observed, fn schema ->
      with true <- :maintenance_unverified in schema.reasons,
           %{expires_at: expires_at} = verdict <- Map.get(cached, schema.prefix),
           true <- expires_at > now do
        verdict
      else
        _ -> schema
      end
    end)
  end

  defp registration_state(%{instance: instance} = state, instance), do: state

  defp registration_state(state, instance), do: %{state | instance: instance, schemas: []}

  defp running_instance(repo, dynamic_repo) do
    with pid when is_pid(pid) <- GenServer.whereis(dynamic_repo),
         true <- Process.alive?(pid),
         %{repo: ^repo} <- Ecto.Adapter.lookup_meta(pid) do
      {:ok, pid}
    else
      _ -> repo_unavailable()
    end
  rescue
    ArgumentError -> repo_unavailable()
  end

  defp repo_unavailable,
    do: {:error, Error.new(:checkout_unavailable, "maintenance install Repo is not running")}

  defp read_status(state, repo, prefixes, deadline, roles) do
    target = %{repo_module: repo, dynamic_repo: state.dynamic_repo}

    Postgres.with_dynamic_repo(target, fn ->
      Maintenance.read_status(state.install, repo, prefixes, deadline, roles)
    end)
  end

  defp check_conflicts(prefixes, state) do
    if Enum.any?(prefixes, fn prefix ->
         Enum.any?(Registry.lookup(@registry, key(state, prefix)), fn {pid, _} -> pid != self() end)
       end),
       do: mismatch(),
       else: :ok
  end

  defp register(schemas, state) do
    previous =
      for schema <- state.schemas,
          {pid, _} <- Registry.lookup(@registry, key(state, schema.prefix)),
          pid == self(),
          do: schema.prefix

    prefixes = Enum.map(schemas, & &1.prefix)

    # Claim additions first. If another install wins a registration race, release
    # our additions and keep the last successful enumeration and verdict.
    case claim_additions(schemas, previous, state) do
      {:ok, _added} ->
        for schema <- schemas, schema.prefix in previous do
          Registry.update_value(@registry, key(state, schema.prefix), fn _ ->
            {state.install, schema}
          end)
        end

        for prefix <- previous -- prefixes, do: Registry.unregister(@registry, key(state, prefix))
        :ok

      {:error, added} ->
        for prefix <- added, do: Registry.unregister(@registry, key(state, prefix))
        mismatch()
    end
  end

  defp claim_additions(schemas, previous, state) do
    schemas
    |> Enum.reject(&(&1.prefix in previous))
    |> Enum.reduce_while({:ok, []}, fn schema, {:ok, added} ->
      case Registry.register(@registry, key(state, schema.prefix), {state.install, schema}) do
        {:ok, _} -> {:cont, {:ok, [schema.prefix | added]}}
        {:error, _} -> {:halt, {:error, added}}
      end
    end)
  end

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(elem(state.timer, 0))
    now = System.monotonic_time(:millisecond)

    next =
      state.schemas
      |> Enum.map(&(&1.expires_at - now))
      |> Enum.filter(&(&1 > 0))
      |> Enum.min(fn -> state.interval end)

    tick = make_ref()
    ref = Process.send_after(self(), {:refresh, tick}, min(state.interval, next))
    %{state | timer: {ref, tick}}
  end

  defp key(state, prefix), do: {state.repo, state.instance, prefix}

  defp mismatch,
    do: {:error, Error.new(:install_mismatch, "maintenance schema belongs to a different install")}

  defp verify_oban(install) do
    case Install.settings(install) do
      %{runner: :external} -> :ok
      %{runner: :oban, oban_instance: instance} -> AshOnetime.Oban.verify_running(install, instance)
    end
  end
end
