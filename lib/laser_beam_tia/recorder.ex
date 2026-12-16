defmodule LaserBeamTia.Recorder do
  @moduledoc """
  Records all seven runtime and compile-time dependency signals of an Elixir test run inside the
  BEAM:

  1. **Functions & modules executed** — OTP 27+ native JIT `:code.set_coverage_mode(:function_counters)`
     (with automatic `:call_count` fallback on non-JIT runtimes). Modules copied by Mimic are
     counted through Mimic's renamed original module, and a module a test stubs through Mimic is
     recorded as used. A module whose counters are lost during a unit (deleted, reloaded, or
     replaced by a mocking library) is recorded in `opaque_modules`: any change to it selects the unit.
  2. **Runtime config keys** — isolated OTP 27+ `:trace` session (`:set_on_spawn`) on
     `Application` and `:application` env lookups (`get_env`, `fetch_env`, `fetch_env!`, `get_all_env`).
  3. **Compile-time config keys** — `Application.compile_env` entries from `LaserBeamTia.CompilerGraph`.
  4. **Database tables queried** — auto-discovered Ecto Telemetry SQL extraction plus raw
     `Postgrex.{query,query!}` tracing (including AshPostgres UUID/hyphenated tenant schemas).
  5. **Runtime repo files & scripts** — `File.*`, `:file.*`, and `Code.{require_file,eval_file,compile_file}`.
  6. **Compile-time `@external_resource` files** — from `LaserBeamTia.CompilerGraph`.
  7. **Compile-time/macro dependents** — attached to the manifest via `LaserBeamTia.CompilerGraph`.
  """

  alias LaserBeamTia.{CompilerGraph, Identifiers, SqlTables}
  alias LaserBeamTia.Recorder.{Counters, EctoTelemetry, Tracer}

  @type counter_backend :: :function_counters | :call_count

  @type session :: %{
          app_mods: [module()],
          backend: counter_backend(),
          compiler_graph: CompilerGraph.t(),
          tracer: map(),
          handler_id: String.t(),
          ecto_events: [[atom()]],
          cwd: String.t(),
          test_files: [String.t()]
        }

  @type recording :: %{
          modules: [String.t()],
          functions: [String.t()],
          opaque_modules: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files_read: [String.t()],
          test_files: [String.t()],
          duration_ms: non_neg_integer() | nil
        }

  @doc """
  Starts a recording session and returns a session handle for `reset/1`, `snapshot/2`, and `stop/1`.

  ## Options
  - `:apps` — list of OTP app atoms whose modules should be tracked (required).
  - `:ecto_events` — list of Telemetry event paths to inspect for SQL queries
    (e.g. `[[:my_app, :repo, :query]]`).
  - `:cwd` — repo root for normalizing `files_read` (defaults to `File.cwd!()`).
  - `:test_files` — test file paths recorded alongside this unit.
  - `:counter_backend` — `:auto` (default: `:function_counters` on OTP 27+ JIT, else `:call_count`),
    `:function_counters`, or `:call_count`.
  - `:compiler_graph` — optional pre-built `CompilerGraph.t()` (built once when recording many files).
  """
  @spec start(keyword()) :: session()
  def start(opts) when is_list(opts) do
    apps = Keyword.fetch!(opts, :apps)
    ecto_events = Keyword.get(opts, :ecto_events, [])
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    test_files = Keyword.get(opts, :test_files, [])
    app_mods = collect_app_modules(apps)

    compiler_graph =
      Keyword.get_lazy(opts, :compiler_graph, fn ->
        CompilerGraph.build(cwd: cwd, app_mods: app_mods)
      end)

    backend = Counters.choose_backend(Keyword.get(opts, :counter_backend, :auto))
    handler_id = "laser-beam-tia-#{System.unique_integer([:positive])}"
    tracer = Tracer.start(cwd)

    try do
      EctoTelemetry.attach(handler_id, ecto_events, tracer.collector)
      Counters.enable(backend, app_mods)
    rescue
      error ->
        cleanup_partial_start(handler_id, ecto_events, backend, app_mods, tracer)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        cleanup_partial_start(handler_id, ecto_events, backend, app_mods, tracer)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    %{
      app_mods: app_mods,
      backend: backend,
      compiler_graph: compiler_graph,
      tracer: tracer,
      handler_id: handler_id,
      ecto_events: ecto_events,
      cwd: cwd,
      test_files: test_files
    }
  end

  @doc "Enables OTP 27+ native JIT `:function_counters` coverage mode prior to app startup."
  @spec enable_coverage_mode() :: :ok
  defdelegate enable_coverage_mode(), to: Counters

  @doc "Auto-discovers Ecto Telemetry query event prefixes for `apps` via `:ecto_repos`."
  @spec discover_ecto_events([atom()]) :: [[atom()]]
  defdelegate discover_ecto_events(apps), to: EctoTelemetry, as: :discover_events

  @doc "Returns whether OTP 27+ native JIT `:function_counters` coverage is supported on this VM."
  @spec function_counters_supported?() :: boolean()
  defdelegate function_counters_supported?(), to: Counters

  @doc "Extracts lowercase SQL table names referenced by a binary or iodata SQL statement."
  @spec extract_tables(iodata() | term()) :: [String.t()]
  defdelegate extract_tables(sql), to: SqlTables, as: :extract

  @doc """
  Resets all runtime counters and collected signals in place without tearing down tracing,
  telemetry, or JIT coverage — designed for fast per-file recording inside a single BEAM VM.
  """
  @spec reset(session()) :: :ok
  def reset(%{app_mods: app_mods, backend: backend, tracer: tracer}) do
    Counters.reset(backend, app_mods)
    Tracer.reset(tracer)
  end

  @doc "Snapshots all signals captured since `start/1` or the last `reset/1` without stopping."
  @spec snapshot(session(), keyword()) :: recording()
  def snapshot(%{app_mods: app_mods, backend: backend, tracer: tracer} = session, opts \\ []) do
    collected = Tracer.snapshot(tracer)
    harvest = Counters.harvest(backend, app_mods)
    test_files = Keyword.get(opts, :test_files, session.test_files)
    duration_ms = Keyword.get(opts, :duration_ms)
    build_record(harvest, collected, session, test_files, duration_ms)
  end

  @doc "Stops a recording session, detaches counters/tracing/telemetry, and returns the record."
  @spec stop(session()) :: recording()
  def stop(%{app_mods: app_mods, backend: backend, tracer: tracer} = session) do
    EctoTelemetry.detach(session.handler_id, session.ecto_events)
    collected = Tracer.stop(tracer)

    harvest =
      try do
        Counters.harvest(backend, app_mods)
      after
        Counters.disable(backend, app_mods)
      end

    build_record(harvest, collected, session, session.test_files, nil)
  end

  @doc "Executes `fun` while recording all signals, returning `{result, record}`."
  @spec record(keyword(), (-> result)) :: {result, recording()} when result: term()
  def record(opts, fun) when is_list(opts) and is_function(fun, 0) do
    session = start(opts)

    try do
      res = fun.()
      {res, stop(session)}
    rescue
      error ->
        _ = stop(session)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        _ = stop(session)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp cleanup_partial_start(handler_id, ecto_events, backend, app_mods, tracer) do
    EctoTelemetry.detach(handler_id, ecto_events)
    _ = Tracer.stop(tracer)
    Counters.disable(backend, app_mods)
    :ok
  rescue
    _ -> :ok
  end

  defp build_record(
         {hit_mods, hit_funs, opaque_mods},
         collected,
         session,
         test_files,
         duration_ms
       ) do
    stubbed_mods = stubbed_app_modules(collected.stubbed_modules, session.app_mods)

    mod_names =
      (hit_mods ++ stubbed_mods)
      |> Enum.map(&Identifiers.module_name/1)
      |> Identifiers.sort_uniq()

    graph = session.compiler_graph

    compile_env_keys =
      Enum.flat_map(mod_names, &Map.get(graph.compile_env_by_module, &1, []))

    external_files =
      Enum.flat_map(mod_names, &Map.get(graph.external_resources_by_module, &1, []))

    %{
      modules: mod_names,
      functions: Identifiers.sort_uniq(hit_funs),
      opaque_modules:
        opaque_mods |> Enum.map(&Identifiers.module_name/1) |> Identifiers.sort_uniq(),
      config_keys: Identifiers.sort_uniq(collected.config_keys ++ compile_env_keys),
      db_tables: Identifiers.sort_uniq(collected.db_tables),
      files_read: Identifiers.sort_uniq(collected.files_read ++ external_files),
      test_files:
        test_files
        |> Enum.map(&Identifiers.normalize_path(&1, session.cwd))
        |> Identifiers.sort_uniq(),
      duration_ms: duration_ms
    }
  end

  # A test that stubs a module through Mimic depends on that module's public interface even when
  # the real code never runs.
  defp stubbed_app_modules([], _app_mods), do: []

  defp stubbed_app_modules(stubbed, app_mods) do
    stubbed = MapSet.new(stubbed)
    Enum.filter(app_mods, &MapSet.member?(stubbed, &1))
  end

  defp collect_app_modules(apps) do
    apps
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(fn app ->
      case :application.get_key(app, :modules) do
        {:ok, mods} -> mods
        _ -> []
      end
    end)
    |> Enum.uniq()
  end
end
