defmodule LaserBeamTia.Selector do
  @moduledoc """
  Matches classified git diff signals against a recorded `LaserBeamTia.Manifest` — supporting
  exact function-level (`\"Mod.fun/arity\"`) JIT matching, transitive `compile_dependents`
  expansion, Untested-Diff X-Ray (`uncovered_functions`), fail-fast risk & duration ordering,
  and `disjoint?/2` proofs for concurrent merge-queue batching.
  """

  alias LaserBeamTia.{CompilerGraph, DiffClassifier, Identifiers, Manifest}
  alias LaserBeamTia.Selector.Reporter

  @type selection :: %{
          mode: :selective | :full_fallback,
          fallback_reason: String.t() | nil,
          selected_units: [String.t()],
          skipped_units: [String.t()],
          new_test_files: [String.t()],
          always_run_tests: [String.t()],
          selected_test_files: [String.t()],
          expanded_modules: [String.t()],
          uncovered_functions: [String.t()],
          reasons_by_unit: %{String.t() => [String.t()]},
          changed_files: [String.t()]
        }

  @doc """
  Selects impacted units and concrete test files (ordered fail-fast by risk tier and recorded
  `duration_ms`) from `manifest` given a `DiffClassifier.classification()`.

  ## Options
  - `:cwd` — when provided, filters `new_test_files`, `always_run_tests`, and
    `selected_test_files` to files that currently exist on disk so deleted test files are never
    passed to `mix test`.
  - `:always_run_tests` — list of test file paths (e.g. repo-wide architecture or ratchet tests)
    that must run on every selective invocation regardless of the diff.
  """
  @spec select(Manifest.t(), DiffClassifier.classification(), keyword()) :: selection()
  def select(%{units: units} = manifest, classification, opts \\ []) when is_map(units) do
    cwd = Keyword.get(opts, :cwd)
    all_units = units |> Map.keys() |> Enum.sort()

    always_run_tests =
      opts
      |> Keyword.get(:always_run_tests, [])
      |> filter_existing(cwd)
      |> Identifiers.sort_uniq()

    new_test_files = find_new_test_files(units, classification.test_files, always_run_tests, cwd)

    cond do
      map_size(units) == 0 ->
        build_fallback_selection(
          units,
          all_units,
          "empty manifest (0 recorded units)",
          new_test_files,
          always_run_tests,
          classification.changed_files,
          cwd
        )

      is_binary(classification.full_fallback_reason) ->
        build_fallback_selection(
          units,
          all_units,
          classification.full_fallback_reason,
          new_test_files,
          always_run_tests,
          classification.changed_files,
          cwd
        )

      true ->
        compile_deps = Map.get(manifest, :compile_dependents, %{})
        runtime_deps = Map.get(manifest, :runtime_dependents, %{})

        select_units(
          units,
          all_units,
          {compile_deps, runtime_deps},
          classification,
          new_test_files,
          always_run_tests,
          cwd
        )
    end
  end

  @doc """
  Returns `true` iff two selections are both `:selective`, neither has untested changed functions,
  and they touch completely disjoint units, test files, and changed files — proving two
  concurrent PRs cannot collide in a merge queue.
  """
  @spec disjoint?(selection(), selection()) :: boolean()
  def disjoint?(%{mode: :selective} = a, %{mode: :selective} = b) do
    a_unc = Map.get(a, :uncovered_functions, [])
    b_unc = Map.get(b, :uncovered_functions, [])
    a_new = Map.get(a, :new_test_files, [])
    b_new = Map.get(b, :new_test_files, [])

    not (a_unc != [] and b_new != []) and
      not (b_unc != [] and a_new != []) and
      MapSet.disjoint?(MapSet.new(a.selected_units), MapSet.new(b.selected_units)) and
      MapSet.disjoint?(MapSet.new(a.selected_test_files), MapSet.new(b.selected_test_files))
  end

  def disjoint?(_a, _b), do: false

  @doc "Formats a `selection()` as a concise GitHub Step Summary Markdown report."
  @spec format_markdown(selection(), keyword()) :: String.t()
  defdelegate format_markdown(selection, opts \\ []), to: Reporter

  @doc """
  Formats a `selection()` as newline-separated test file paths (fail-fast ordered) ready to pass
  to `mix test`. Returns `fallback_token` (default `\"ALL\"`) when `selection.mode == :full_fallback`.
  """
  @spec format_files(selection(), keyword()) :: String.t()
  defdelegate format_files(selection, opts \\ []), to: Reporter

  @doc "Encodes a `selection()` to JSON."
  @spec to_json(selection()) :: String.t()
  defdelegate to_json(selection), to: Reporter

  defp build_fallback_selection(
         units,
         all_units,
         reason,
         new_test_files,
         always_run_tests,
         changed_files,
         cwd
       ) do
    selected_test_files =
      collect_selected_test_files(units, all_units, %{}, new_test_files, always_run_tests, cwd)

    %{
      mode: :full_fallback,
      fallback_reason: reason,
      selected_units: all_units,
      skipped_units: [],
      new_test_files: new_test_files,
      always_run_tests: always_run_tests,
      selected_test_files: selected_test_files,
      expanded_modules: [],
      uncovered_functions: [],
      reasons_by_unit: Map.new(all_units, &{&1, ["fallback:#{reason}"]}),
      changed_files: changed_files
    }
  end

  defp select_units(
         units,
         all_units,
         compile_deps,
         classification,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    case unmapped_config_keys(classification.config_keys, units) do
      [] ->
        build_selective_result(
          units,
          all_units,
          compile_deps,
          classification,
          new_test_files,
          always_run_tests,
          cwd
        )

      unmapped ->
        reason = "unmapped config key changed: #{Enum.join(unmapped, ", ")}"

        build_fallback_selection(
          units,
          all_units,
          reason,
          new_test_files,
          always_run_tests,
          classification.changed_files,
          cwd
        )
    end
  end

  defp build_selective_result(
         units,
         all_units,
         {compile_deps, runtime_deps},
         classification,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    direct_mods = MapSet.new(classification.modules)
    changed_funs = Map.get(classification, :functions, [])
    direct_funs = MapSet.new(changed_funs)

    fun_mods =
      changed_funs
      |> Enum.map(&Identifiers.mfa_module/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    compile_seeds =
      (classification.modules ++
         Enum.filter(
           fun_mods,
           &(Map.has_key?(compile_deps, &1) or Map.has_key?(runtime_deps, &1))
         ))
      |> Enum.uniq()

    seed_set = MapSet.new(compile_seeds)

    expanded_list =
      CompilerGraph.expand_compile_dependents(compile_seeds, compile_deps, runtime_deps)

    transitive_mods =
      expanded_list
      |> Enum.reject(&(MapSet.member?(direct_mods, &1) or MapSet.member?(seed_set, &1)))
      |> MapSet.new()

    cfg_set = MapSet.new(classification.config_keys)

    cfg_apps =
      classification.config_keys
      |> Enum.map(&config_app_prefix/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    signals = %{
      direct_mods: direct_mods,
      direct_funs: direct_funs,
      fun_mods: fun_mods,
      transitive_mods: transitive_mods,
      cfg_set: cfg_set,
      cfg_apps: cfg_apps,
      tbl_set: MapSet.new(classification.db_tables),
      test_set: MapSet.new(classification.test_files),
      always_set: MapSet.new(always_run_tests),
      changed_files: classification.files
    }

    reasons_by_unit =
      Enum.reduce(all_units, %{}, fn unit, acc ->
        entry = Map.fetch!(units, unit)
        reasons = unit_reasons(entry, signals)
        if reasons == [], do: acc, else: Map.put(acc, unit, reasons)
      end)

    selected = reasons_by_unit |> Map.keys() |> Enum.sort()
    skipped = Enum.reject(all_units, &Map.has_key?(reasons_by_unit, &1))

    selected_test_files =
      collect_selected_test_files(
        units,
        selected,
        reasons_by_unit,
        new_test_files,
        always_run_tests,
        cwd
      )

    uncovered_functions = find_uncovered_functions(changed_funs, units)

    %{
      mode: :selective,
      fallback_reason: nil,
      selected_units: selected,
      skipped_units: skipped,
      new_test_files: new_test_files,
      always_run_tests: always_run_tests,
      selected_test_files: selected_test_files,
      expanded_modules: MapSet.to_list(transitive_mods) |> Enum.sort(),
      uncovered_functions: uncovered_functions,
      reasons_by_unit: reasons_by_unit,
      changed_files: classification.changed_files
    }
  end

  defp unit_reasons(entry, signals) do
    always_hits =
      entry.test_files
      |> Enum.filter(&MapSet.member?(signals.always_set, &1))
      |> Enum.map(&"always_run:#{&1}")

    direct_tests =
      entry.test_files
      |> Enum.filter(&MapSet.member?(signals.test_set, &1))
      |> Enum.map(&"test:#{&1}")

    mods =
      entry.modules
      |> Enum.filter(&MapSet.member?(signals.direct_mods, &1))
      |> Enum.map(&"module:#{&1}")

    funs = match_functions(entry, signals.direct_funs, signals.fun_mods)

    compile_mods =
      entry.modules
      |> Enum.filter(&MapSet.member?(signals.transitive_mods, &1))
      |> Enum.map(&"compile_dep:#{&1}")

    cfgs =
      entry.config_keys
      |> Enum.filter(&config_signal_hit?(&1, signals.cfg_set, signals.cfg_apps))
      |> Enum.map(&"config:#{&1}")

    tbls =
      entry.db_tables
      |> Enum.filter(&MapSet.member?(signals.tbl_set, &1))
      |> Enum.map(&"table:#{&1}")

    files =
      entry.files_read
      |> Enum.filter(&file_signal_hit?(&1, signals.changed_files))
      |> Enum.map(&"file:#{&1}")

    Enum.uniq(
      always_hits ++ direct_tests ++ funs ++ mods ++ compile_mods ++ cfgs ++ tbls ++ files
    )
  end

  defp match_functions(entry, direct_funs, fun_mods) do
    if MapSet.size(direct_funs) == 0 do
      []
    else
      recorded_funs = Map.get(entry, :functions, [])

      # Function-level detail is unknown for every module of a module-only entry (v2 manifests and
      # `:call_count`), and for the entry's `opaque_modules`: any change in them is a hit.
      module_only =
        if recorded_funs == [], do: entry.modules, else: Map.get(entry, :opaque_modules, [])

      module_hits =
        module_only
        |> Enum.filter(&MapSet.member?(fun_mods, &1))
        |> Enum.map(&"module:#{&1}")

      fn_hits =
        recorded_funs
        |> Enum.filter(&MapSet.member?(direct_funs, &1))
        |> Enum.map(&"fn:#{&1}")

      module_hits ++ fn_hits
    end
  end

  defp find_uncovered_functions([], _units), do: []

  defp find_uncovered_functions(changed_funs, units) do
    unit_list = Map.values(units)

    if Enum.any?(unit_list, &(Map.get(&1, :functions, []) != [])) do
      unit_list
      |> Enum.reduce_while(MapSet.new(changed_funs), &drop_covered_functions/2)
      |> MapSet.to_list()
      |> Enum.sort()
    else
      []
    end
  end

  defp drop_covered_functions(entry, acc) do
    covered = Enum.reduce(Map.get(entry, :functions, []), acc, &MapSet.delete(&2, &1))

    next =
      case Map.get(entry, :opaque_modules, []) do
        [] -> covered
        opaque -> MapSet.reject(covered, &(Identifiers.mfa_module(&1) in opaque))
      end

    if MapSet.size(next) == 0, do: {:halt, next}, else: {:cont, next}
  end

  # Only explicit `"app:key"` entries prove a config key was observed in tests.
  # A wildcard `"app:*"` (from one test calling `Application.get_all_env/1`) must NOT
  # suppress fallback for an otherwise unmapped boot-time key in that app.
  defp unmapped_config_keys([], _units), do: []

  defp unmapped_config_keys(changed_keys, units) do
    recorded =
      units
      |> Map.values()
      |> Enum.flat_map(& &1.config_keys)
      |> Enum.reject(&String.ends_with?(&1, ":*"))
      |> MapSet.new()

    changed_keys
    |> Enum.reject(&MapSet.member?(recorded, &1))
    |> Enum.sort()
  end

  defp find_new_test_files(units, changed_test_files, always_run_tests, cwd) do
    known_test_files =
      units
      |> Map.values()
      |> Enum.flat_map(& &1.test_files)
      |> MapSet.new()

    always_set = MapSet.new(always_run_tests)

    unindexed_on_disk =
      if map_size(units) > 0 and is_binary(cwd) do
        cwd
        |> discover_disk_test_files()
        |> Enum.reject(&MapSet.member?(always_set, &1))
      else
        []
      end

    (changed_test_files ++ unindexed_on_disk)
    |> Enum.reject(&MapSet.member?(known_test_files, &1))
    |> filter_existing(cwd)
    |> Identifiers.sort_uniq()
  end

  defp discover_disk_test_files(cwd) do
    patterns = [
      Path.join(cwd, "test/**/*_test.exs"),
      Path.join(cwd, "apps/*/test/**/*_test.exs")
    ]

    patterns
    |> Enum.flat_map(&Path.wildcard/1)
    |> Enum.map(&Path.relative_to(&1, cwd))
    |> Enum.uniq()
  end

  defp collect_selected_test_files(
         units,
         selected_units,
         reasons_by_unit,
         new_test_files,
         always_run_tests,
         cwd
       ) do
    file_ranks =
      selected_units
      |> rank_unit_files(units, reasons_by_unit)
      |> add_new_file_ranks(new_test_files)
      |> add_always_run_ranks(always_run_tests)

    file_ranks
    |> Map.keys()
    |> filter_existing(cwd)
    |> Enum.sort_by(fn file ->
      {tier, dur} = Map.fetch!(file_ranks, file)
      {tier, dur, file}
    end)
  end

  defp rank_unit_files(selected_units, units, reasons_by_unit) do
    Enum.reduce(selected_units, %{}, fn unit, acc ->
      entry = Map.fetch!(units, unit)

      rank =
        {unit_priority_tier(Map.get(reasons_by_unit, unit, [])),
         Map.get(entry, :duration_ms) || 0}

      put_best_ranks(acc, entry.test_files, rank)
    end)
  end

  defp add_new_file_ranks(ranks, new_test_files),
    do: put_best_ranks(ranks, new_test_files, {0, 0})

  defp add_always_run_ranks(ranks, always_run_tests) do
    Enum.reduce(always_run_tests, ranks, &Map.put_new(&2, &1, {3, 0}))
  end

  defp put_best_ranks(ranks, files, rank) do
    Enum.reduce(files, ranks, fn file, acc ->
      Map.update(acc, file, rank, &min(&1, rank))
    end)
  end

  defp unit_priority_tier([]), do: 3
  defp unit_priority_tier(reasons), do: reasons |> Enum.map(&reason_tier/1) |> Enum.min()

  defp reason_tier("test:" <> _), do: 0
  defp reason_tier("fn:" <> _), do: 1
  defp reason_tier("module:" <> _), do: 1
  defp reason_tier("always_run:" <> _), do: 3
  defp reason_tier(_), do: 2

  defp filter_existing(files, nil), do: files

  defp filter_existing(files, cwd) when is_binary(cwd) do
    Enum.filter(files, fn rel -> File.regular?(Path.join(cwd, rel)) end)
  end

  defp config_signal_hit?(recorded_key, cfg_set, cfg_apps) do
    if String.ends_with?(recorded_key, ":*") do
      app = String.trim_trailing(recorded_key, ":*")
      MapSet.member?(cfg_apps, app)
    else
      MapSet.member?(cfg_set, recorded_key)
    end
  end

  defp config_app_prefix(key) do
    case String.split(key, ":", parts: 2) do
      [app, _] -> app
      _ -> nil
    end
  end

  defp file_signal_hit?(recorded_path, changed_files) do
    dir_prefix = String.trim_trailing(recorded_path, "/") <> "/"

    Enum.any?(changed_files, fn changed ->
      changed == recorded_path or String.starts_with?(changed, dir_prefix)
    end)
  end
end
