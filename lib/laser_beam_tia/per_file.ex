defmodule LaserBeamTia.PerFile do
  @moduledoc """
  Runs ExUnit test files one-by-one inside a single booted BEAM VM while resetting OTP 27+ JIT
  function counters (or `:call_count` fallback) and runtime tracers between files.

  Because app startup, database migrations/seeds, and `CompilerGraph` extraction happen only once,
  per-file recording adds only a few milliseconds per test file while producing exact per-file
  dependency manifests — enabling PRs to select only the impacted `*_test.exs` files instead of
  coarse shard buckets.
  """

  alias LaserBeamTia.{Identifiers, Manifest, Recorder}

  @type run_result :: %{
          manifest: Manifest.t(),
          counts: %{
            total: non_neg_integer(),
            failures: non_neg_integer(),
            excluded: non_neg_integer(),
            skipped: non_neg_integer()
          },
          failed_files: [String.t()],
          backend: Recorder.counter_backend()
        }

  @doc """
  Resolves a list of file paths and/or directories into a sorted, deduplicated list of test file
  paths matching `pattern` (default `*_test.exs`). Safe even when directory paths contain glob
  metacharacters (`[`, `]`, `{`, `}`, `*`, `?`).
  """
  @spec expand_test_files([Path.t()], keyword()) :: [String.t()]
  def expand_test_files(paths, opts \\ []) when is_list(paths) do
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    pattern = Keyword.get(opts, :pattern, "*_test.exs")
    matcher = compile_filename_pattern(pattern)

    paths
    |> Enum.flat_map(fn path ->
      abs = path |> Path.expand(cwd) |> Identifiers.canonical_path()
      expand_single_path(abs, matcher)
    end)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Identifiers.normalize_path(&1, cwd))
    |> Identifiers.sort_uniq()
  end

  @doc """
  Executes `test_files` sequentially inside the current BEAM VM, recording a separate manifest
  entry keyed by each repo-relative test file path.

  ## Options
  - `:apps` — list of OTP app atoms to track (required).
  - `:ecto_events` — list of Telemetry event paths to inspect for SQL tables (default `[]`).
  - `:cwd` — repo root directory (default `File.cwd!()`).
  - `:git_sha` — commit SHA attached to the resulting manifest.
  - `:test_helpers` — helper files to require once before the loop (defaults to
    `test/test_helper.exs` and any umbrella `apps/*/test/test_helper.exs`).
  - `:ex_unit_opts` — keyword options merged into `ExUnit.configure/1` after loading test helpers.
  - `:counter_backend` — passed through to `LaserBeamTia.Recorder.start/1`.
  - `:compiler_graph` — optional pre-built `LaserBeamTia.CompilerGraph.t()`.
  """
  @spec record_files([Path.t()], keyword()) :: run_result()
  def record_files(test_files, opts) when is_list(test_files) and is_list(opts) do
    apps = Keyword.fetch!(opts, :apps)
    ecto_events = Keyword.get(opts, :ecto_events, [])
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    git_sha = Keyword.get(opts, :git_sha)
    ex_unit_opts = Keyword.get(opts, :ex_unit_opts, [])

    test_helpers = Keyword.get_lazy(opts, :test_helpers, fn -> default_test_helpers(cwd) end)

    Application.ensure_all_started(:ex_unit)
    Application.put_env(:laser_beam_tia, :per_file_active, true)

    try do
      ExUnit.start(autorun: false)
      load_test_helpers(test_helpers, cwd)
      merge_ex_unit_opts(ex_unit_opts)

      stashed_after_suite = ExUnit.configuration()[:after_suite] || []
      ExUnit.configure(after_suite: [])

      recorder_opts =
        [apps: apps, ecto_events: ecto_events, cwd: cwd]
        |> maybe_put(:counter_backend, Keyword.get(opts, :counter_backend))
        |> maybe_put(:compiler_graph, Keyword.get(opts, :compiler_graph))

      session = Recorder.start(recorder_opts)

      result =
        try do
          {units, counts, failed_files} = run_file_loop(test_files, session, cwd)

          manifest =
            Manifest.new(units,
              git_sha: git_sha,
              compile_dependents: session.compiler_graph.compile_dependents,
              runtime_dependents: Map.get(session.compiler_graph, :runtime_dependents, %{})
            )

          %{
            manifest: manifest,
            counts: counts,
            failed_files: Enum.sort(failed_files),
            backend: session.backend
          }
        after
          _ = Recorder.stop(session)
          ExUnit.configure(after_suite: stashed_after_suite)
        end

      run_after_suite_callbacks(stashed_after_suite, result.counts)
      result
    after
      Application.delete_env(:laser_beam_tia, :per_file_active)
    end
  end

  defp expand_single_path(abs, matcher) do
    cond do
      File.regular?(abs) -> [abs]
      File.dir?(abs) -> walk_dir(abs, matcher)
      true -> Path.wildcard(abs)
    end
  end

  defp walk_dir(dir, matcher) do
    case File.ls(dir) do
      {:ok, entries} -> Enum.flat_map(entries, &walk_entry(dir, &1, matcher))
      {:error, _} -> []
    end
  end

  defp walk_entry(dir, entry, matcher) do
    full = Path.join(dir, entry)

    cond do
      File.dir?(full) -> walk_dir(full, matcher)
      File.regular?(full) and Regex.match?(matcher, entry) -> [full]
      true -> []
    end
  end

  defp compile_filename_pattern(pattern) do
    regex_src =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    Regex.compile!("^" <> regex_src <> "$")
  end

  defp default_test_helpers(cwd) do
    root_helper = Path.join(cwd, "test/test_helper.exs")

    umbrella_helpers =
      case File.ls(Path.join(cwd, "apps")) do
        {:ok, entries} ->
          entries
          |> Enum.sort()
          |> Enum.map(&Path.join([cwd, "apps", &1, "test/test_helper.exs"]))
          |> Enum.filter(&File.regular?/1)

        {:error, _} ->
          []
      end

    if File.regular?(root_helper) do
      [root_helper | umbrella_helpers]
    else
      umbrella_helpers
    end
  end

  defp load_test_helpers(test_helpers, cwd) do
    for helper <- test_helpers do
      abs_helper = Path.expand(helper, cwd)
      if File.regular?(abs_helper), do: Code.require_file(abs_helper)
    end
  end

  # `mix test` always leaves a list in `:exclude`, even when a test helper passes a single tag
  # (`ExUnit.start(exclude: :slow)`). Do the same, so code that reads
  # `ExUnit.configuration()[:exclude]` as a list works and merging command-line tags cannot fail.
  defp merge_ex_unit_opts(ex_unit_opts) do
    existing = ExUnit.configuration()

    ex_unit_opts
    |> Keyword.put_new(:exclude, [])
    |> Enum.map(fn
      {key, tags} when key in [:exclude, :include] ->
        {key, Enum.uniq(List.wrap(existing[key]) ++ tags)}

      other ->
        other
    end)
    |> ExUnit.configure()
  end

  defp run_file_loop(test_files, session, cwd) do
    initial_counts = %{total: 0, failures: 0, excluded: 0, skipped: 0}
    total_files = length(test_files)

    test_files
    |> Enum.with_index(1)
    |> Enum.reduce({%{}, initial_counts, []}, fn {file, idx}, {units, totals, failed} ->
      run_single_file(file, idx, total_files, session, cwd, units, totals, failed)
    end)
  end

  defp run_single_file(file, idx, total_files, session, cwd, units, totals, failed) do
    abs_file = file |> Path.expand(cwd) |> Identifiers.canonical_path()
    rel_file = Identifiers.normalize_path(abs_file, cwd)
    IO.puts("[laser_beam_tia] [#{idx}/#{total_files}] #{rel_file}")

    Recorder.reset(session)
    t0 = System.monotonic_time(:millisecond)
    file_counts = execute_test_file(abs_file)
    duration_ms = max(System.monotonic_time(:millisecond) - t0, 0)
    record = Recorder.snapshot(session, test_files: [rel_file], duration_ms: duration_ms)

    updated_totals = %{
      total: totals.total + Map.get(file_counts, :total, 0),
      failures: totals.failures + Map.get(file_counts, :failures, 0),
      excluded: totals.excluded + Map.get(file_counts, :excluded, 0),
      skipped: totals.skipped + Map.get(file_counts, :skipped, 0)
    }

    updated_failed =
      if Map.get(file_counts, :failures, 0) > 0, do: [rel_file | failed], else: failed

    {Map.put(units, rel_file, record), updated_totals, updated_failed}
  end

  defp execute_test_file(abs_file) do
    Code.unrequire_files([abs_file])
    Code.require_file(abs_file)
    ExUnit.run()
  rescue
    error ->
      IO.puts(:stderr, "[laser_beam_tia] error loading #{abs_file}: #{Exception.message(error)}")
      %{total: 1, failures: 1, excluded: 0, skipped: 0}
  end

  defp run_after_suite_callbacks(callbacks, counts) do
    for callback <- callbacks, is_function(callback, 1) do
      callback.(counts)
    end

    :ok
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
