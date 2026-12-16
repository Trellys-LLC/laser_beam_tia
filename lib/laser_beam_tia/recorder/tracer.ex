defmodule LaserBeamTia.Recorder.Tracer do
  @moduledoc false

  @compile {:no_warn_undefined, [:trace, Postgrex]}

  alias LaserBeamTia.{Identifiers, SqlTables}

  @excluded_prefixes ["_build/", "deps/", ".git/", "/"]
  @ignored_config_apps [:elixir, :ex_unit, :kernel, :stdlib, :logger, :mix]
  @trace_sync_timeout_ms 2_000
  @collector_timeout_ms 5_000

  @type t :: %{
          collector: pid(),
          monitor_ref: reference(),
          trace_session: term() | nil
        }

  @type collected :: %{
          config_keys: [String.t()],
          db_tables: [String.t()],
          files_read: [String.t()],
          stubbed_modules: [module()]
        }

  @doc "Starts an off-heap collector process and attaches global call tracing."
  @spec start(String.t()) :: t()
  def start(cwd) when is_binary(cwd) do
    canon_cwd = Identifiers.canonical_path(cwd)

    {collector, monitor_ref} =
      spawn_monitor(fn ->
        :erlang.process_flag(:message_queue_data, :off_heap)
        collect_loop(empty_state(canon_cwd))
      end)

    try do
      trace_session = enable_global_tracing(collector)
      %{collector: collector, monitor_ref: monitor_ref, trace_session: trace_session}
    rescue
      error ->
        stop_collector_now(collector, monitor_ref)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        stop_collector_now(collector, monitor_ref)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  @doc "Synchronizes in-flight traces and resets the collector's sets in place."
  @spec reset(t()) :: :ok
  def reset(%{collector: collector, monitor_ref: monitor_ref, trace_session: trace_session}) do
    sync_traces(trace_session)
    ref = make_ref()
    send(collector, {:reset, ref, self()})

    receive do
      {:reset_ok, ^ref} -> :ok
      {:DOWN, ^monitor_ref, :process, ^collector, _reason} -> :ok
    after
      @collector_timeout_ms -> :ok
    end
  end

  @doc "Synchronizes in-flight traces and snapshots the collector without stopping tracing."
  @spec snapshot(t()) :: collected()
  def snapshot(%{collector: collector, monitor_ref: monitor_ref, trace_session: trace_session}) do
    sync_traces(trace_session)
    ref = make_ref()
    send(collector, {:snapshot, ref, self()})

    receive do
      {:snapshot_ok, ^ref, state} -> to_collected(state)
      {:DOWN, ^monitor_ref, :process, ^collector, _reason} -> empty_collected()
    after
      @collector_timeout_ms -> empty_collected()
    end
  end

  @doc "Disables tracing, syncs remaining in-flight trace events, and drains the collector."
  @spec stop(t()) :: collected()
  def stop(%{collector: collector, monitor_ref: monitor_ref, trace_session: trace_session}) do
    disable_and_sync_tracing(trace_session)
    drain_collector(collector, monitor_ref)
  end

  defp enable_global_tracing(collector) do
    if trace_sessions_supported?() do
      session = :trace.session_create(:laser_beam_tia, collector, [])
      apply_trace_patterns(fn mfa, ms -> :trace.function(session, mfa, ms, [:global]) end)
      :trace.process(session, :all, true, [:call, :set_on_spawn])
      session
    else
      apply_trace_patterns(fn mfa, ms -> :erlang.trace_pattern(mfa, ms, [:global]) end)
      :erlang.trace(:all, true, [:call, :set_on_spawn, {:tracer, collector}])
      nil
    end
  end

  defp disable_and_sync_tracing(nil) do
    :erlang.trace(:all, false, [:call, :set_on_spawn])
    sync_traces(nil)
    apply_trace_patterns(fn mfa, _ms -> :erlang.trace_pattern(mfa, false, [:global]) end)
    :ok
  end

  defp disable_and_sync_tracing(session) do
    try do
      :trace.process(session, :all, false, [:call, :set_on_spawn])
      sync_traces(session)
    after
      :trace.session_destroy(session)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp sync_traces(nil) do
    ref = :erlang.trace_delivered(:all)
    await_trace_delivered(ref)
  end

  defp sync_traces(session) do
    ref = :trace.delivered(session, :all)
    await_trace_delivered(ref)
  rescue
    _ -> :ok
  end

  defp await_trace_delivered(ref) do
    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      @trace_sync_timeout_ms ->
        flush_trace_delivered(ref)
        :ok
    end
  end

  defp flush_trace_delivered(ref) do
    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    after
      0 -> :ok
    end
  end

  defp trace_sessions_supported? do
    Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3)
  end

  defp apply_trace_patterns(install_fn) do
    config_ms_2_3 = config_app_match_spec([2, 3])
    config_ms_1 = config_app_match_spec([1])

    for fun <- [:get_env, :fetch_env, :fetch_env!] do
      install_fn.({Application, fun, :_}, config_ms_2_3)
    end

    install_fn.({Application, :get_all_env, 1}, config_ms_1)
    install_fn.({:application, :get_env, :_}, config_ms_2_3)
    install_fn.({:application, :get_all_env, 1}, config_ms_1)

    for {mod, fun} <- file_and_code_funs() do
      install_fn.({mod, fun, :_}, true)
    end

    if Code.ensure_loaded?(Postgrex) do
      # Send ONLY the SQL statement (`$2`) rather than copying `conn` and multi-MB query params.
      sql_ms = [
        {[:_, :"$2", :_], [], [{:message, :"$2"}]},
        {[:_, :"$2", :_, :_], [], [{:message, :"$2"}]}
      ]

      install_fn.({Postgrex, :query, :_}, sql_ms)
      install_fn.({Postgrex, :query!, :_}, sql_ms)
    end

    if Code.ensure_loaded?(Mimic) do
      # A test that stubs `Mod` depends on `Mod` even if `Mod`'s code never runs. Send only the
      # first argument: the module, or the `&Mod.fun/arity` capture given to `reject/1`.
      first_arg_ms = [{:"$1", [], [{:message, {:hd, :"$1"}}]}]

      for fun <- [:stub, :stub_with, :expect, :reject] do
        install_fn.({Mimic, fun, :_}, first_arg_ms)
      end
    end
  end

  defp config_app_match_spec(arities) do
    # Filter out noisy internal OTP/Elixir apps in C before allocating trace messages.
    guards =
      Enum.map(@ignored_config_apps, fn app -> {:"=/=", :"$1", app} end)

    for arity <- arities do
      args = [:"$1" | List.duplicate(:_, arity - 1)]
      {args, [{:is_atom, :"$1"} | guards], []}
    end
  end

  defp file_and_code_funs do
    [
      {Code, :require_file},
      {Code, :eval_file},
      {Code, :compile_file},
      {File, :read},
      {File, :read!},
      {File, :ls},
      {File, :ls!},
      {File, :open},
      {File, :open!},
      {File, :stream!},
      {File, :exists?},
      {File, :regular?},
      {File, :dir?},
      {File, :stat},
      {File, :stat!},
      {:file, :read_file},
      {:file, :list_dir},
      {:file, :consult}
    ]
  end

  defp drain_collector(collector, monitor_ref) do
    ref = make_ref()
    send(collector, {:done, ref, self()})

    receive do
      {:collected, ^ref, state} ->
        Process.demonitor(monitor_ref, [:flush])
        to_collected(state)

      {:DOWN, ^monitor_ref, :process, ^collector, _reason} ->
        empty_collected()
    after
      @collector_timeout_ms ->
        stop_collector_now(collector, monitor_ref)
        empty_collected()
    end
  end

  defp stop_collector_now(collector, monitor_ref) do
    Process.exit(collector, :kill)

    receive do
      {:DOWN, ^monitor_ref, :process, ^collector, _reason} -> :ok
    after
      100 -> Process.demonitor(monitor_ref, [:flush])
    end
  end

  defp empty_state(cwd),
    do: %{cwd: cwd, config_keys: %{}, db_tables: %{}, files_read: %{}, stubbed_modules: %{}}

  defp empty_collected,
    do: %{config_keys: [], db_tables: [], files_read: [], stubbed_modules: []}

  defp to_collected(state) do
    %{
      config_keys: state.config_keys |> Map.keys() |> Enum.sort(),
      db_tables: state.db_tables |> Map.keys() |> Enum.sort(),
      files_read: state.files_read |> Map.keys() |> Enum.sort(),
      stubbed_modules: state.stubbed_modules |> Map.keys() |> Enum.sort()
    }
  end

  defp collect_loop(state) do
    receive do
      {:trace, _pid, :call, {mod, fun, [app, key | _]}}
      when mod in [Application, :application] and fun in [:get_env, :fetch_env, :fetch_env!] and
             is_atom(app) and app not in @ignored_config_apps ->
        entry = Identifiers.config_key(app, key)
        collect_loop(%{state | config_keys: Map.put(state.config_keys, entry, true)})

      {:trace, _pid, :call, {mod, :get_all_env, [app]}}
      when mod in [Application, :application] and is_atom(app) and
             app not in @ignored_config_apps ->
        entry = "#{app}:*"
        collect_loop(%{state | config_keys: Map.put(state.config_keys, entry, true)})

      {:trace, _pid, :call, {mod, _fun, [path | _]}} when mod in [Code, File, :file] ->
        collect_loop(maybe_record_file(state, path))

      {:trace, _pid, :call, {Postgrex, _fun, _arity}, sql} ->
        collect_loop(record_tables(state, SqlTables.extract(sql)))

      {:trace, _pid, :call, {Mimic, _fun, _args}, stubbed} ->
        collect_loop(record_stubbed_module(state, stubbed))

      {:trace, _pid, :call, {Postgrex, fun, [_conn, sql | _]}} when fun in [:query, :query!] ->
        collect_loop(record_tables(state, SqlTables.extract(sql)))

      {:table, tbl} when is_binary(tbl) ->
        collect_loop(%{state | db_tables: Map.put(state.db_tables, tbl, true)})

      {:reset, ref, from} ->
        send(from, {:reset_ok, ref})
        collect_loop(empty_state(state.cwd))

      {:snapshot, ref, from} ->
        send(from, {:snapshot_ok, ref, state})
        collect_loop(state)

      {:done, ref, from} ->
        send(from, {:collected, ref, state})

      _other ->
        collect_loop(state)
    end
  end

  defp maybe_record_file(state, path) do
    case coerce_path(path) do
      {:ok, str} ->
        rel = Identifiers.normalize_path(str, state.cwd)

        if repo_file?(rel) do
          %{state | files_read: Map.put(state.files_read, rel, true)}
        else
          state
        end

      :error ->
        state
    end
  end

  defp record_tables(state, []), do: state

  defp record_tables(state, tables) do
    db_tables = Enum.reduce(tables, state.db_tables, &Map.put(&2, &1, true))
    %{state | db_tables: db_tables}
  end

  defp record_stubbed_module(state, mod) when is_atom(mod),
    do: %{state | stubbed_modules: Map.put(state.stubbed_modules, mod, true)}

  defp record_stubbed_module(state, fun) when is_function(fun) do
    {:module, mod} = Function.info(fun, :module)
    record_stubbed_module(state, mod)
  end

  defp record_stubbed_module(state, _other), do: state

  defp coerce_path(path) when is_binary(path), do: {:ok, path}

  defp coerce_path(path) when is_list(path) do
    {:ok, IO.chardata_to_string(path)}
  rescue
    _ -> :error
  end

  defp coerce_path(_), do: :error

  defp repo_file?(""), do: false
  defp repo_file?("."), do: false

  defp repo_file?(rel) do
    not Enum.any?(@excluded_prefixes, &String.starts_with?(rel, &1)) and
      not String.starts_with?(rel, "..")
  end
end
