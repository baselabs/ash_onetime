# SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC
#
# SPDX-License-Identifier: MIT

defmodule AshOnetime.Install do
  @moduledoc """
  Declares and supervises maintenance for an AshOnetime store.

  Put the declaration after its Repo and, for an Oban runner, after its Oban instance
  in the application's supervision tree.
  """

  use Spark.Dsl, default_extensions: [extensions: [AshOnetime.Install.Dsl]]

  alias AshOnetime.Error
  alias AshOnetime.Install.Server
  alias AshOnetime.Maintenance.Deadline
  alias Spark.Dsl.Extension

  @allow_test_disable Application.compile_env(:ash_onetime, :enforce_maintenance, true) == false

  @doc "Starts the declaration's supervised registration."
  def start_link(install), do: Server.start_link(install)

  @doc "Refreshes the live schema registration and database verdict."
  def refresh(install), do: Server.refresh(install)

  @impl Spark.Dsl
  def handle_before_compile(_options) do
    quote do
      @doc false
      def child_spec(_options) do
        %{id: __MODULE__, start: {AshOnetime.Install, :start_link, [__MODULE__]}}
      end
    end
  end

  # Only a build compiled with enforce_maintenance: false may switch enforcement off at
  # runtime. Every other build compiles only the enforced block, so no caller carries a
  # conditional on a constant.
  if @allow_test_disable do
    @doc false
    defmacro when_enforced(do: enforced, else: disabled) do
      quote do
        if Application.get_env(:ash_onetime, :enforce_maintenance) != false,
          do: unquote(enforced),
          else: unquote(disabled)
      end
    end
  else
    @doc false
    defmacro when_enforced(do: enforced, else: _disabled), do: enforced
  end

  @doc false
  def declared?(module) when is_atom(module) and not is_nil(module),
    do: Code.ensure_loaded?(module) and Spark.Dsl.is?(module, __MODULE__)

  def declared?(_module), do: false

  @doc false
  def repo(install) do
    with true <- declared?(install),
         repo when is_atom(repo) and not is_nil(repo) <- resolve(option(install, :install, :repo)),
         true <- Code.ensure_loaded?(repo) and function_exported?(repo, :get_dynamic_repo, 0) do
      {:ok, repo}
    else
      _ -> {:error, Error.new(:install_mismatch, "maintenance install Repo is invalid")}
    end
  end

  @doc false
  def prefixes(install) do
    prefixes =
      case option(install, :install, :prefixes) do
        nil -> [option(install, :install, :prefix)]
        {module, function, args} -> apply(module, function, args)
      end

    if is_list(prefixes) and Enum.all?(prefixes, &identifier?/1),
      do: {:ok, Enum.uniq(prefixes)},
      else: enumeration_failed()
  rescue
    _exception -> enumeration_failed()
  catch
    _kind, _reason -> enumeration_failed()
  end

  @doc false
  def roles(install) do
    maintainer = resolve(option(install, :install, :maintenance_role))
    readers = resolve(option(install, :install, :status_roles))

    with true <- identifier?(maintainer),
         true <- is_list(readers),
         readers <- Enum.map(readers, &resolve/1),
         true <- Enum.all?(readers, &identifier?/1) do
      {:ok, maintainer, Enum.uniq(readers)}
    else
      _ -> {:error, Error.new(:install_mismatch, "maintenance role configuration is invalid")}
    end
  end

  @doc false
  def settings(install) do
    every = seconds(option(install, :maintenance, :every, {1, :hour}))
    overdue = option(install, :maintenance, :overdue_after)

    %{
      runner: option(install, :maintenance, :runner),
      oban_instance: option(install, :maintenance, :oban_instance, Oban),
      every: every,
      overdue_after: if(overdue, do: seconds(overdue), else: every * 2),
      refuse_after: seconds(option(install, :maintenance, :refuse_after, {7, :day})),
      months_ahead: option(install, :maintenance, :months_ahead, 6),
      minimum_window: elem(option(install, :maintenance, :minimum_window, {1, :month}), 0),
      batch_size: option(install, :maintenance, :batch_size, 500),
      partition_limit: option(install, :maintenance, :partition_limit, 8),
      reap_after: seconds(option(install, :maintenance, :reap_after, {7, :day})),
      run_timeout_ms: option(install, :maintenance, :run_timeout_ms, 65_000),
      status_timeout_ms: option(install, :maintenance, :status_timeout_ms, 65_000)
    }
  end

  @doc false
  def validate(dsl) do
    settings = settings(dsl)

    with :ok <- validate_install(dsl),
         :ok <- validate_runner(settings),
         :ok <- validate_cadence(settings),
         :ok <- validate_windows(settings) do
      validate_budgets(settings)
    end
  end

  defp validate_install(dsl) do
    prefix = option(dsl, :install, :prefix)
    prefixes = option(dsl, :install, :prefixes)

    cond do
      is_nil(option(dsl, :install, :repo)) or is_nil(option(dsl, :install, :maintenance_role)) ->
        {:error, "install requires repo and maintenance_role"}

      is_nil(prefix) == is_nil(prefixes) or (prefix && not identifier?(prefix)) ->
        {:error, "install requires exactly one valid prefix or prefixes callback"}

      true ->
        :ok
    end
  end

  defp validate_runner(settings) do
    cond do
      settings.runner not in [:external, :oban] ->
        {:error, "maintenance requires a runner"}

      settings.runner == :oban and not Code.ensure_loaded?(Oban.Worker) ->
        {:error, "the Oban runner requires Oban"}

      true ->
        :ok
    end
  end

  defp validate_cadence(settings) do
    cond do
      not (settings.every < settings.overdue_after and
               settings.overdue_after < settings.refuse_after) ->
        {:error, "maintenance requires every < overdue_after < refuse_after"}

      settings.runner == :oban and is_nil(AshOnetime.Oban.cron(settings.every)) ->
        {:error, "Oban requires a cadence representable in a static cron schedule"}

      true ->
        :ok
    end
  end

  defp validate_windows(settings) do
    cond do
      settings.months_ahead not in 1..24 or settings.minimum_window not in 1..24 ->
        {:error, "partition windows must be between 1 and 24 months"}

      settings.batch_size not in 1..10_000 or settings.partition_limit not in 1..128 ->
        {:error, "maintenance batch or partition limit is outside its bounds"}

      true ->
        :ok
    end
  end

  defp validate_budgets(settings) do
    cond do
      not Deadline.valid_budget?(settings.run_timeout_ms) ->
        {:error, "run_timeout_ms must be in 5001..2147483647"}

      not Deadline.valid_budget?(settings.status_timeout_ms) ->
        {:error, "status_timeout_ms must be in 5001..2147483647"}

      settings.reap_after not in 86_400..315_576_000_000 ->
        {:error, "reap_after is outside the PostgreSQL maintenance bounds"}

      true ->
        :ok
    end
  end

  @doc false
  def resolve({:config, app, key}), do: Application.get_env(app, key)
  def resolve(value), do: value

  @doc false
  # rule:prefix-length-bound
  def identifier?(value) do
    is_binary(value) and byte_size(value) in 1..63 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp option(dsl, section, name, default \\ nil),
    do: Extension.get_opt(dsl, [section], name, default)

  defp seconds({count, :second}), do: count
  defp seconds({count, :minute}), do: count * 60
  defp seconds({count, :hour}), do: count * 3_600
  defp seconds({count, :day}), do: count * 86_400

  defp enumeration_failed,
    do: {:error, Error.new(:prefix_enumeration_failed, "maintenance schema enumeration failed")}
end
