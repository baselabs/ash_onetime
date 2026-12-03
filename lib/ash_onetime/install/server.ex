# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Install.Server do
  @moduledoc false

  use GenServer

  alias AshOnetime.{Error, Install, Maintenance}
  alias AshOnetime.Maintenance.{Deadline, Status}
  alias AshOnetime.Store.Postgres

  require Install

  @registry AshOnetime.Install.Registry

  def start_link(install) do
    Install.when_enforced do
      case Install.repo(install) do
        {:ok, repo} ->
          identity = repo_identity(repo.get_dynamic_repo())
          GenServer.start_link(__MODULE__, {install, repo, identity}, name: install)

        {:error, _error} = error ->
          emit_failed_refresh(install, [], Install.prefixes(install))
          error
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
    identity = repo_identity(target.dynamic_repo)

    case Registry.lookup(@registry, {target.repo_module, identity, target.prefix}) do
      [{pid, {install, verdict}}] -> admit_registered(target, identity, pid, install, verdict)
      [] -> {:error, :maintenance_undeclared}
    end
  end

  defp admit_registered(target, identity, pid, install, verdict) do
    cond do
      not Process.alive?(pid) ->
        {:error, :maintenance_undeclared}

      install != target.install ->
        {:error, :install_mismatch}

      not running_repo?(target.repo_module, identity) ->
        {:error, :maintenance_unverified}

      # rule:maintenance-verdict-expiry
      verdict.expires_at <= System.monotonic_time(:millisecond) ->
        {:error, :maintenance_unverified}

      :maintenance_unverified in verdict.reasons ->
        {:error, :maintenance_unverified}

      verdict.refused? ->
        {:error, :maintenance_overdue}

      true ->
        :ok
    end
  end

  @impl GenServer
  def init({install, repo, dynamic_repo}) do
    state = %{
      install: install,
      repo: repo,
      dynamic_repo: dynamic_repo,
      interval: Status.refresh_interval(Install.settings(install)),
      schemas: [],
      timer: nil
    }

    # {:error, error} returns the error from start_link and exits normally, so a failed
    # startup does not take down the linked caller.
    case read_and_register(state, :startup) do
      {:ok, state} -> {:ok, schedule(state)}
      {:error, error} -> {:error, error}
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

  defp read_and_register(state, phase \\ :refresh) do
    %{repo: repo, install: install, dynamic_repo: dynamic_repo} = state
    enumeration = Install.prefixes(install)

    with :ok <- verify_runner(install, phase),
         :ok <- require_running_repo(repo, dynamic_repo),
         {:ok, budget} <- Deadline.budget([], Install.settings(install).status_timeout_ms),
         {:ok, prefixes} <- enumeration,
         {:ok, maintainer, readers} <- Install.roles(install),
         :ok <- check_conflicts(prefixes, state),
         {:ok, status} <- read_status(state, repo, prefixes, budget, {maintainer, readers}),
         schemas = retain_verified_schemas(status.schemas, state.schemas),
         :ok <- register(schemas, state) do
      Enum.each(status.schemas, &Status.emit_retention(install, &1))
      {:ok, %{state | schemas: schemas}}
    else
      {:error, _error} = error ->
        emit_failed_refresh(install, state.schemas, enumeration)
        error
    end
  end

  defp emit_failed_refresh(install, schemas, enumeration) do
    declared =
      case enumeration do
        {:ok, prefixes} -> prefixes
        {:error, _error} -> []
      end

    prefixes = Enum.uniq(declared ++ Enum.map(schemas, & &1.prefix))

    Enum.each(if(prefixes == [], do: [nil], else: prefixes), fn prefix ->
      Status.emit_retention_unavailable(install, prefix)
    end)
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

  defp repo_identity(repo) when is_pid(repo) do
    # An unregistered process reports its registered name as [].
    case Process.info(repo, :registered_name) do
      {:registered_name, name} when is_atom(name) -> name
      _ -> repo
    end
  end

  defp repo_identity(repo), do: repo

  defp running_repo?(repo, identity) do
    with pid when is_pid(pid) <- GenServer.whereis(identity),
         true <- Process.alive?(pid),
         %{repo: ^repo} <- Ecto.Adapter.lookup_meta(pid) do
      true
    else
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  defp require_running_repo(repo, identity) do
    if running_repo?(repo, identity),
      do: :ok,
      else: {:error, Error.new(:checkout_unavailable, "maintenance install Repo is not running")}
  end

  defp read_status(state, repo, prefixes, budget, roles) do
    target = %{repo_module: repo, dynamic_repo: state.dynamic_repo}

    Postgres.with_dynamic_repo(target, fn ->
      Maintenance.read_status(state.install, repo, prefixes, budget, roles)
    end)
  end

  defp check_conflicts(prefixes, state) do
    if Enum.any?(prefixes, &registered_elsewhere?(state, &1)), do: mismatch(), else: :ok
  end

  defp registered_elsewhere?(state, prefix) do
    Enum.any?(Registry.lookup(@registry, key(state, prefix)), fn {pid, _} ->
      pid != self() and Process.alive?(pid)
    end)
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
        update_registrations(schemas, previous, state)
        for prefix <- previous -- prefixes, do: Registry.unregister(@registry, key(state, prefix))
        :ok

      {:error, added} ->
        for prefix <- added, do: Registry.unregister(@registry, key(state, prefix))
        mismatch()
    end
  end

  defp update_registrations(schemas, previous, state) do
    for schema <- schemas, schema.prefix in previous do
      Registry.update_value(@registry, key(state, schema.prefix), fn _ ->
        {state.install, schema}
      end)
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

  defp key(state, prefix), do: {state.repo, state.dynamic_repo, prefix}

  defp mismatch,
    do:
      {:error, Error.new(:install_mismatch, "maintenance schema belongs to a different install")}

  defp verify_runner(_install, :refresh), do: :ok

  defp verify_runner(install, :startup) do
    case Install.settings(install) do
      %{runner: :external} ->
        :ok

      %{runner: :oban, oban_instance: instance} ->
        AshOnetime.Oban.verify_running(install, instance)
    end
  end
end
