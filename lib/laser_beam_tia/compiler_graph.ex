defmodule LaserBeamTia.CompilerGraph do
  @moduledoc """
  Extracts compile-time dependency intelligence straight from Elixir's Mix compiler manifest
  (`compile.elixir`) and loaded BEAM module attributes — with zero subprocesses:

  1. **Compile-time, export, co-defined sibling, and compile-connected runtime dependents**
     (`compile_dependents`: `%{source_mod => [dependent_mods]}`):
     When a macro, struct, behaviour, `@derive`, Ash DSL extension, or helper called at compile
     time changes, every module compiled against it is transitively expanded.
  2. **Compile-time config keys** (`compile_env_by_module`: `%{mod => ["app:key", ...]}`):
     Captures `Application.compile_env/2,3` keys baked into modules at compile time.
  3. **`@external_resource` files** (`external_resources_by_module`: `%{mod => [rel_path, ...]}`):
     Captures templates (`.heex`), `.tsv`, `.md`, and fixture files embedded at compile time.
  """

  @compile {:no_warn_undefined, [Mix.Compilers.Elixir, Mix.Project]}

  require Logger

  alias LaserBeamTia.Identifiers
  alias Mix.Compilers.Elixir, as: ElixirCompiler

  @type t :: %{
          compile_dependents: %{String.t() => [String.t()]},
          runtime_dependents: %{String.t() => [String.t()]},
          compile_env_by_module: %{String.t() => [String.t()]},
          external_resources_by_module: %{String.t() => [String.t()]}
        }

  @doc """
  Reads the compile-time dependency graph for `manifest_paths` (defaults to the current Mix
  project's `compile.elixir` manifests, including umbrella apps) and merges `@external_resource`
  attributes from `app_mods`.
  """
  @spec build(keyword()) :: t()
  def build(opts \\ []) do
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    app_mods = Keyword.get(opts, :app_mods, [])
    manifest_paths = Keyword.get_lazy(opts, :manifest_paths, &default_manifest_paths/0)

    raw_sources =
      manifest_paths
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&read_raw_sources/1)
      |> Enum.reject(&(&1 == %{}))

    all_app_mods =
      raw_sources
      |> Enum.flat_map(&Map.values/1)
      |> Enum.flat_map(&source_defined_modules/1)
      |> MapSet.new()

    from_manifests =
      raw_sources
      |> Enum.map(&extract_from_sources(&1, cwd, all_app_mods))
      |> merge_graphs()

    attr_externals = collect_module_external_resources(app_mods, cwd)

    %{
      from_manifests
      | external_resources_by_module:
          merge_list_maps(from_manifests.external_resources_by_module, attr_externals)
    }
  end

  @doc """
  Expands `seed_modules` transitively through `compile_dependents` (and optionally
  compile-connected `runtime_dependents` chains: `Consumer --compile--> Macro --runtime*--> Helper`)
  so editing a macro, struct, protocol, or compile-time helper automatically includes every module
  compiled against it without storing a quadratic Cartesian closure in the manifest.
  """
  @spec expand_compile_dependents(
          [String.t()],
          %{String.t() => [String.t()]},
          %{String.t() => [String.t()]}
        ) :: [String.t()]
  def expand_compile_dependents(seed_modules, compile_dependents, runtime_dependents \\ %{})
      when is_list(seed_modules) and is_map(compile_dependents) and is_map(runtime_dependents) do
    seed_set = MapSet.new(seed_modules)

    if map_size(runtime_dependents) == 0 do
      bfs(seed_modules, compile_dependents, seed_set) |> Enum.sort()
    else
      expand_fixed_point(seed_set, compile_dependents, runtime_dependents) |> Enum.sort()
    end
  end

  defp expand_fixed_point(visited, compile_deps, runtime_deps) do
    direct_compile = bfs(MapSet.to_list(visited), compile_deps, visited)
    runtime_reached = bfs(MapSet.to_list(direct_compile), runtime_deps, direct_compile)

    connected_consumers =
      Enum.reduce(runtime_reached, direct_compile, fn mod, acc ->
        case Map.get(compile_deps, mod) do
          nil -> acc
          consumers -> Enum.reduce(consumers, acc, &MapSet.put(&2, &1))
        end
      end)

    if MapSet.size(connected_consumers) > MapSet.size(visited) do
      expand_fixed_point(connected_consumers, compile_deps, runtime_deps)
    else
      connected_consumers
    end
  end

  @doc "Merges multiple compiler graphs into one normalized graph."
  @spec merge_graphs([t()]) :: t()
  def merge_graphs(graphs) do
    Enum.reduce(graphs, empty_graph(), fn g, acc ->
      %{
        compile_dependents: merge_list_maps(acc.compile_dependents, g.compile_dependents),
        runtime_dependents:
          merge_list_maps(acc.runtime_dependents, Map.get(g, :runtime_dependents, %{})),
        compile_env_by_module:
          merge_list_maps(acc.compile_env_by_module, g.compile_env_by_module),
        external_resources_by_module:
          merge_list_maps(acc.external_resources_by_module, g.external_resources_by_module)
      }
    end)
  end

  @doc false
  def read_elixir_manifest(path, cwd) do
    sources = read_raw_sources(path)

    app_mod_set =
      sources
      |> Map.values()
      |> Enum.flat_map(&source_defined_modules/1)
      |> MapSet.new()

    extract_from_sources(sources, Identifiers.canonical_path(cwd), app_mod_set)
  end

  defp bfs([], _graph, visited), do: visited

  defp bfs([mod | rest], graph, visited) do
    dependents = Map.get(graph, mod, [])

    {new_queue, new_visited} =
      Enum.reduce(dependents, {rest, visited}, fn dep, {q, seen} ->
        if MapSet.member?(seen, dep) do
          {q, seen}
        else
          {[dep | q], MapSet.put(seen, dep)}
        end
      end)

    bfs(new_queue, graph, new_visited)
  end

  defp read_raw_sources(path) do
    if Code.ensure_loaded?(ElixirCompiler) and
         function_exported?(ElixirCompiler, :read_manifest, 1) do
      case ElixirCompiler.read_manifest(path) do
        {_modules, sources} when is_map(sources) ->
          validate_source_records(sources, path)
          sources

        _ ->
          %{}
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  defp validate_source_records(sources, path) do
    case Enum.find(Map.values(sources), fn entry ->
           not (is_tuple(entry) and tuple_size(entry) >= 12 and elem(entry, 0) == :source)
         end) do
      nil ->
        :ok

      unexpected ->
        Logger.warning(
          "[laser_beam_tia] unexpected Mix compile.elixir source record shape in #{path}: " <>
            "#{inspect(unexpected, limit: 3)}"
        )
    end
  end

  defp extract_from_sources(sources, cwd, app_mod_set) do
    Enum.reduce(sources, empty_graph(), fn {src_path, tuple}, acc ->
      defined = source_defined_modules(tuple)

      if defined == [] do
        acc
      else
        defined_names = Enum.map(defined, &Identifiers.module_name/1)
        compile_env_keys = source_compile_env_keys(tuple)
        external_paths = source_external_paths(tuple, cwd)

        acc
        |> maybe_add_lib_compile_edges(src_path, tuple, defined_names, app_mod_set)
        |> add_per_module(:compile_env_by_module, defined_names, compile_env_keys)
        |> add_per_module(:external_resources_by_module, defined_names, external_paths)
      end
    end)
  end

  defp maybe_add_lib_compile_edges(acc, src_path, tuple, defined_names, app_mod_set) do
    if test_source_path?(src_path) do
      acc
    else
      compile_refs = source_compile_refs(tuple, app_mod_set)
      export_refs = source_export_refs(tuple, app_mod_set)
      all_refs = Enum.uniq(compile_refs ++ export_refs)

      acc
      |> add_dependents(:compile_dependents, all_refs, defined_names)
      |> add_sibling_edges(defined_names)
    end
  end

  defp test_source_path?(path) when is_binary(path) do
    String.starts_with?(path, "test/") or String.contains?(path, "/test/")
  end

  defp test_source_path?(_), do: false

  # Links modules co-defined in the same `.ex` file (e.g. `MyApp.User` and `@derive` / Ash
  # submodules) using a linear star (`hub <-> each sibling`) so BFS reaches every sibling in <=2
  # hops without generating O(k^2) edges per resource file.
  defp add_sibling_edges(acc, [_single]), do: acc

  defp add_sibling_edges(acc, [hub | rest]) do
    updated =
      acc.compile_dependents
      |> Map.update(hub, rest, &Identifiers.sort_uniq(&1 ++ rest))
      |> then(fn map ->
        Enum.reduce(rest, map, fn sibling, inner ->
          Map.update(inner, sibling, [hub], &Identifiers.sort_uniq([hub | &1]))
        end)
      end)

    %{acc | compile_dependents: updated}
  end

  defp add_dependents(acc, field, refs, defined_names) do
    updated =
      Enum.reduce(refs, Map.fetch!(acc, field), fn ref_mod, map ->
        ref_name = Identifiers.module_name(ref_mod)
        others = Enum.reject(defined_names, &(&1 == ref_name))

        if others == [] do
          map
        else
          Map.update(map, ref_name, others, &Identifiers.sort_uniq(&1 ++ others))
        end
      end)

    Map.put(acc, field, updated)
  end

  defp add_per_module(acc, _field, _mods, []), do: acc

  defp add_per_module(acc, field, defined_names, values) do
    updated =
      Enum.reduce(defined_names, Map.fetch!(acc, field), fn mod_name, map ->
        Map.update(map, mod_name, values, &Identifiers.sort_uniq(&1 ++ values))
      end)

    Map.put(acc, field, updated)
  end

  # Elixir 1.18/1.19 `:source` record layout in `compile.elixir`:
  #   0: :source, 4: compile_references, 5: export_references, 6: runtime_references,
  #   7: compile_env, 8: external, 11: modules
  defp source_defined_modules(tuple)
       when is_tuple(tuple) and tuple_size(tuple) >= 12 and elem(tuple, 0) == :source do
    case elem(tuple, 11) do
      mods when is_list(mods) -> Enum.filter(mods, &is_atom/1)
      _ -> []
    end
  end

  defp source_defined_modules(_), do: []

  defp source_compile_refs(tuple, app_mod_set)
       when is_tuple(tuple) and tuple_size(tuple) >= 5 and elem(tuple, 0) == :source do
    filter_app_mods(elem(tuple, 4), app_mod_set)
  end

  defp source_compile_refs(_, _), do: []

  defp source_export_refs(tuple, app_mod_set)
       when is_tuple(tuple) and tuple_size(tuple) >= 6 and elem(tuple, 0) == :source do
    filter_app_mods(elem(tuple, 5), app_mod_set)
  end

  defp source_export_refs(_, _), do: []

  defp filter_app_mods(list, app_mod_set) when is_list(list) do
    list
    |> Enum.filter(&(is_atom(&1) and MapSet.member?(app_mod_set, &1)))
    |> Enum.uniq()
  end

  defp filter_app_mods(_, _), do: []

  defp source_compile_env_keys(tuple)
       when is_tuple(tuple) and tuple_size(tuple) >= 8 and elem(tuple, 0) == :source do
    tuple
    |> elem(7)
    |> safe_list()
    |> Enum.flat_map(fn
      {app, [], _val} when is_atom(app) -> ["#{app}:*"]
      {app, [key | _], _val} when is_atom(app) -> [Identifiers.config_key(app, key)]
      {app, key, _val} when is_atom(app) -> [Identifiers.config_key(app, key)]
      _ -> []
    end)
    |> Identifiers.sort_uniq()
  end

  defp source_compile_env_keys(_), do: []

  defp source_external_paths(tuple, cwd)
       when is_tuple(tuple) and tuple_size(tuple) >= 9 and elem(tuple, 0) == :source do
    tuple
    |> elem(8)
    |> safe_list()
    |> Enum.flat_map(fn
      {path, _, _} when is_binary(path) -> [Identifiers.normalize_path(path, cwd)]
      path when is_binary(path) -> [Identifiers.normalize_path(path, cwd)]
      _ -> []
    end)
    |> Enum.reject(&outside_repo?/1)
    |> Identifiers.sort_uniq()
  end

  defp source_external_paths(_, _), do: []

  defp collect_module_external_resources(app_mods, cwd) do
    Enum.reduce(app_mods, %{}, fn mod, acc ->
      paths =
        mod
        |> external_resources_of()
        |> Enum.map(&Identifiers.normalize_path(&1, cwd))
        |> Enum.reject(&outside_repo?/1)
        |> Identifiers.sort_uniq()

      if paths == [], do: acc, else: Map.put(acc, Identifiers.module_name(mod), paths)
    end)
  end

  defp external_resources_of(mod) do
    mod.__info__(:attributes)
    |> Keyword.get_values(:external_resource)
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
  rescue
    _ -> []
  end

  defp default_manifest_paths do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() != nil do
      if Mix.Project.umbrella?() do
        build_lib = Path.join(Mix.Project.build_path(), "lib")

        Mix.Project.apps_paths()
        |> Map.keys()
        |> Enum.map(fn app ->
          Path.join([build_lib, Atom.to_string(app), ".mix", "compile.elixir"])
        end)
      else
        [Path.join(Mix.Project.manifest_path(), "compile.elixir")]
      end
    else
      []
    end
  end

  defp empty_graph do
    %{
      compile_dependents: %{},
      runtime_dependents: %{},
      compile_env_by_module: %{},
      external_resources_by_module: %{}
    }
  end

  defp merge_list_maps(a, b) do
    Map.merge(a, b, fn _k, v1, v2 -> Identifiers.sort_uniq(v1 ++ v2) end)
  end

  defp safe_list(list) when is_list(list), do: list
  defp safe_list(_), do: []

  defp outside_repo?(rel),
    do: rel == "" or String.starts_with?(rel, "/") or String.starts_with?(rel, "..")
end
