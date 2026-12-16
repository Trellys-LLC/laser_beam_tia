defmodule LaserBeamTia.Manifest do
  @moduledoc """
  Versioned JSON manifest (schema v3, backwards-compatible with v2) storing per-unit / per-file
  runtime dependency signals and compile-time dependency edges recorded inside the BEAM.

  Each unit entry records all signals touched while running its tests:
  - `modules`: application modules entered during the test run
  - `functions`: exact `\"Mod.fun/arity\"` functions invoked during the test run (OTP 27+ JIT)
  - `opaque_modules`: modules from `modules` whose function-level detail is unknown, because their
    counters were lost during the run (deleted, reloaded, or replaced by a mocking library). Any
    change to them selects the unit. Omitted from JSON when empty.
  - `config_keys`: `[\"app:key\", ...]` from runtime `Application` lookups and `compile_env`
  - `db_tables`: SQL table names touched via Ecto Telemetry and raw Postgrex queries
  - `files_read`: repo-relative paths from runtime `File.*`/`:file.*`/`Code.*` and `@external_resource`
  - `test_files`: test files executed in this unit
  - `duration_ms`: measured wall-clock runtime of the unit in milliseconds (optional)

  The manifest also carries `compile_dependents` (`%{source_mod => [dependent_mods]}`) so the
  selector transitively expands changed macros, structs, behaviours, and compile-time constants.
  """

  alias LaserBeamTia.Identifiers

  @schema_version 3
  @supported_versions [2, 3]

  @type unit_entry :: %{
          modules: [String.t()],
          functions: [String.t()],
          opaque_modules: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files_read: [String.t()],
          test_files: [String.t()],
          duration_ms: non_neg_integer() | nil
        }

  @type t :: %{
          version: pos_integer(),
          recorded_at: String.t(),
          git_sha: String.t() | nil,
          compile_dependents: %{String.t() => [String.t()]},
          runtime_dependents: %{String.t() => [String.t()]},
          units: %{String.t() => unit_entry()}
        }

  @doc "Builds a normalized schema v3 manifest from a map of `unit_name => unit_entry`."
  @spec new(%{String.t() => unit_entry()}, keyword()) :: t()
  def new(units, opts \\ []) when is_map(units) do
    compile_dependents =
      opts
      |> Keyword.get(:compile_dependents, %{})
      |> normalize_dependents()

    runtime_dependents =
      opts
      |> Keyword.get(:runtime_dependents, %{})
      |> normalize_dependents()

    %{
      version: @schema_version,
      recorded_at: Keyword.get(opts, :recorded_at) || DateTime.utc_now() |> DateTime.to_iso8601(),
      git_sha: Keyword.get(opts, :git_sha),
      compile_dependents: compile_dependents,
      runtime_dependents: runtime_dependents,
      units: Map.new(units, fn {name, entry} -> {to_string(name), normalize_entry(entry)} end)
    }
  end

  @doc """
  Serializes `manifest` to JSON and writes it atomically to `path`, creating parent dirs.

  When `path` ends in `".gz"`, the JSON payload is transparently gzip-compressed using OTP's
  built-in `:zlib.gzip/1` (typically 8–15× smaller for multi-thousand-file manifests).
  """
  @spec write!(t(), Path.t()) :: :ok
  def write!(manifest, path) do
    path |> Path.dirname() |> File.mkdir_p!()
    encoded = (manifest |> to_wire() |> :json.encode() |> IO.iodata_to_binary()) <> "\n"
    payload = if String.ends_with?(path, ".gz"), do: :zlib.gzip(encoded), else: encoded
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp, payload)
    File.rename!(tmp, path)
  end

  @doc """
  Reads, JSON-decodes (transparently decompressing gzipped payloads), and validates a manifest
  from `path`.
  """
  @spec read(Path.t()) :: {:ok, t()} | {:error, term()}
  def read(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, json_bin} <- maybe_gunzip(raw),
         {:ok, decoded} <- decode_json(json_bin) do
      parse_wire(decoded)
    end
  end

  @doc """
  Merges a list of partial manifests (e.g., one per CI shard or test file) into one manifest.
  Unions duplicate unit entries and merges `compile_dependents` cleanly.
  """
  @spec merge([t()], keyword()) :: t()
  def merge(manifests, opts \\ []) when is_list(manifests) do
    git_sha =
      Keyword.get(opts, :git_sha) ||
        Enum.find_value(manifests, &Map.get(&1, :git_sha))

    units =
      Enum.reduce(manifests, %{}, fn manifest, acc ->
        Enum.reduce(Map.get(manifest, :units, %{}), acc, fn {unit, entry}, inner ->
          Map.update(inner, unit, normalize_entry(entry), &union_entries(&1, entry))
        end)
      end)

    compile_dependents = merge_dependent_maps(manifests, :compile_dependents)
    runtime_dependents = merge_dependent_maps(manifests, :runtime_dependents)

    new(units,
      git_sha: git_sha,
      compile_dependents: compile_dependents,
      runtime_dependents: runtime_dependents
    )
  end

  defp merge_dependent_maps(manifests, key) do
    Enum.reduce(manifests, %{}, fn manifest, acc ->
      deps = Map.get(manifest, key, %{})
      Map.merge(acc, deps, fn _k, a, b -> Identifiers.sort_uniq(a ++ b) end)
    end)
  end

  @doc """
  Incrementally patches `base` with fresh per-unit recordings from `delta` (replacing updated
  entries in place so stale module/function/table edges are removed rather than unioned).

  When `delta.compile_dependents` is non-empty, it replaces `base.compile_dependents` with the
  current complete `compile.elixir` graph.

  ## Options
  - `:git_sha` — override commit SHA (defaults to `delta.git_sha || base.git_sha`).
  - `:prune_cwd` — when provided, drops per-file units whose `*_test.exs` file no longer exists
    on disk under `prune_cwd` and removes deleted paths from `test_files`.
  """
  @spec patch(t(), t(), keyword()) :: t()
  def patch(base, delta, opts \\ []) when is_map(base) and is_map(delta) do
    git_sha = Keyword.get(opts, :git_sha) || Map.get(delta, :git_sha) || Map.get(base, :git_sha)
    prune_cwd = Keyword.get(opts, :prune_cwd)

    merged_units =
      base
      |> Map.get(:units, %{})
      |> Map.merge(Map.get(delta, :units, %{}))
      |> maybe_prune_units(prune_cwd)

    compile_dependents = prefer_non_empty_map(delta, base, :compile_dependents)
    runtime_dependents = prefer_non_empty_map(delta, base, :runtime_dependents)

    new(merged_units,
      git_sha: git_sha,
      compile_dependents: compile_dependents,
      runtime_dependents: runtime_dependents
    )
  end

  defp prefer_non_empty_map(delta, base, key) do
    delta_map = Map.get(delta, key, %{})
    if map_size(delta_map) > 0, do: delta_map, else: Map.get(base, key, %{})
  end

  defp maybe_prune_units(units, nil), do: units

  defp maybe_prune_units(units, cwd) when is_binary(cwd) do
    Enum.reduce(units, %{}, fn {unit, entry}, acc ->
      prune_single_unit(acc, unit, entry, cwd)
    end)
  end

  defp prune_single_unit(acc, unit, entry, cwd) do
    if String.ends_with?(unit, "_test.exs") and not File.regular?(Path.join(cwd, unit)) do
      acc
    else
      keep_or_drop_unit(acc, unit, entry, cwd)
    end
  end

  defp keep_or_drop_unit(acc, unit, entry, cwd) do
    orig_files = field(entry, :test_files)
    kept_files = Enum.filter(orig_files, &File.regular?(Path.join(cwd, &1)))

    if orig_files != [] and kept_files == [] do
      acc
    else
      Map.put(acc, unit, Map.put(entry, :test_files, kept_files))
    end
  end

  defp normalize_entry(entry) do
    %{
      modules: entry |> field(:modules) |> sort_uniq_strings(),
      functions: entry |> field(:functions) |> sort_uniq_strings(),
      opaque_modules: entry |> field(:opaque_modules) |> sort_uniq_strings(),
      config_keys: entry |> field(:config_keys) |> sort_uniq_strings(),
      db_tables: entry |> field(:db_tables) |> sort_uniq_strings(),
      files_read: entry |> field(:files_read) |> sort_uniq_strings(),
      test_files: entry |> field(:test_files) |> sort_uniq_strings(),
      duration_ms:
        normalize_duration(Map.get(entry, :duration_ms) || Map.get(entry, "duration_ms"))
    }
  end

  defp normalize_duration(n) when is_integer(n) and n >= 0, do: n
  defp normalize_duration(_), do: nil

  defp normalize_dependents(deps) when is_map(deps) do
    Map.new(deps, fn {k, v} -> {to_string(k), sort_uniq_strings(List.wrap(v))} end)
  end

  defp normalize_dependents(_), do: %{}

  defp union_entries(a, b) do
    b = normalize_entry(b)

    %{
      modules: Identifiers.sort_uniq(a.modules ++ b.modules),
      functions: Identifiers.sort_uniq(a.functions ++ b.functions),
      opaque_modules: Identifiers.sort_uniq(a.opaque_modules ++ b.opaque_modules),
      config_keys: Identifiers.sort_uniq(a.config_keys ++ b.config_keys),
      db_tables: Identifiers.sort_uniq(a.db_tables ++ b.db_tables),
      files_read: Identifiers.sort_uniq(a.files_read ++ b.files_read),
      test_files: Identifiers.sort_uniq(a.test_files ++ b.test_files),
      duration_ms: sum_durations(a.duration_ms, b.duration_ms)
    }
  end

  defp sum_durations(nil, nil), do: nil
  defp sum_durations(a, nil), do: a
  defp sum_durations(nil, b), do: b
  defp sum_durations(a, b), do: a + b

  defp field(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key)) || []
  end

  defp sort_uniq_strings(list) do
    list
    |> Enum.map(&to_string/1)
    |> Identifiers.sort_uniq()
  end

  defp to_wire(manifest) do
    base = %{
      "version" => manifest.version,
      "recorded_at" => manifest.recorded_at,
      "git_sha" => nil_to_null(manifest.git_sha),
      "compile_dependents" => manifest.compile_dependents,
      "units" => Map.new(manifest.units, fn {unit, entry} -> {unit, unit_to_wire(entry)} end)
    }

    runtime_deps = Map.get(manifest, :runtime_dependents, %{})

    if map_size(runtime_deps) > 0,
      do: Map.put(base, "runtime_dependents", runtime_deps),
      else: base
  end

  defp unit_to_wire(entry) do
    wire = %{
      "modules" => entry.modules,
      "functions" => entry.functions,
      "config_keys" => entry.config_keys,
      "db_tables" => entry.db_tables,
      "files_read" => entry.files_read,
      "test_files" => entry.test_files,
      "duration_ms" => nil_to_null(entry.duration_ms)
    }

    case entry.opaque_modules do
      [] -> wire
      opaque -> Map.put(wire, "opaque_modules", opaque)
    end
  end

  defp parse_wire(%{"version" => version, "units" => units} = data)
       when version in @supported_versions and is_map(units) do
    with {:ok, parsed_units} <- validate_units(units),
         {:ok, parsed_deps} <- validate_dependents(Map.get(data, "compile_dependents", %{})),
         {:ok, parsed_rdeps} <- validate_dependents(Map.get(data, "runtime_dependents", %{})),
         {:ok, recorded_at} <- validate_optional_string(Map.get(data, "recorded_at", "")),
         {:ok, git_sha} <- validate_optional_string(Map.get(data, "git_sha")) do
      {:ok,
       %{
         version: version,
         recorded_at: recorded_at || "",
         git_sha: git_sha,
         compile_dependents: parsed_deps,
         runtime_dependents: parsed_rdeps,
         units: parsed_units
       }}
    end
  end

  defp parse_wire(%{"version" => version}) when is_integer(version),
    do: {:error, {:unsupported_manifest_version, version}}

  defp parse_wire(_other), do: {:error, :invalid_manifest}

  defp validate_units(units) do
    Enum.reduce_while(units, {:ok, %{}}, &validate_unit_pair/2)
  end

  defp validate_unit_pair({unit, entry}, {:ok, acc}) when is_binary(unit) and is_map(entry) do
    case validate_unit_entry(entry) do
      {:ok, normalized} -> {:cont, {:ok, Map.put(acc, unit, normalized)}}
      {:error, reason} -> {:halt, {:error, {:invalid_unit, unit, reason}}}
    end
  end

  defp validate_unit_pair({unit, _entry}, _acc) do
    {:halt, {:error, {:invalid_unit, unit, :expected_map}}}
  end

  defp validate_unit_entry(entry) do
    with {:ok, modules} <- validate_string_list(Map.get(entry, "modules", [])),
         {:ok, functions} <- validate_string_list(Map.get(entry, "functions", [])),
         {:ok, opaque_modules} <- validate_string_list(Map.get(entry, "opaque_modules", [])),
         {:ok, config_keys} <- validate_string_list(Map.get(entry, "config_keys", [])),
         {:ok, db_tables} <- validate_string_list(Map.get(entry, "db_tables", [])),
         {:ok, files_read} <- validate_string_list(Map.get(entry, "files_read", [])),
         {:ok, test_files} <- validate_string_list(Map.get(entry, "test_files", [])),
         {:ok, duration_ms} <- validate_duration(Map.get(entry, "duration_ms")) do
      {:ok,
       %{
         modules: Identifiers.sort_uniq(modules),
         functions: Identifiers.sort_uniq(functions),
         opaque_modules: Identifiers.sort_uniq(opaque_modules),
         config_keys: Identifiers.sort_uniq(config_keys),
         db_tables: Identifiers.sort_uniq(db_tables),
         files_read: Identifiers.sort_uniq(files_read),
         test_files: Identifiers.sort_uniq(test_files),
         duration_ms: duration_ms
       }}
    end
  end

  defp validate_dependents(deps) when is_map(deps) do
    Enum.reduce_while(deps, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      with true <- is_binary(k),
           {:ok, list} <- validate_string_list(v) do
        {:cont, {:ok, Map.put(acc, k, Identifiers.sort_uniq(list))}}
      else
        _ -> {:halt, {:error, {:invalid_compile_dependents, k}}}
      end
    end)
  end

  defp validate_dependents(_), do: {:error, :invalid_compile_dependents}

  defp validate_string_list(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: {:error, :expected_string_list}
  end

  defp validate_string_list(_), do: {:error, :expected_string_list}

  defp nil_to_null(nil), do: :null
  defp nil_to_null(val), do: val

  defp validate_duration(v) when v in [nil, :null, "nil"], do: {:ok, nil}
  defp validate_duration(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp validate_duration(_), do: {:error, :invalid_duration}

  defp validate_optional_string(v) when v in [nil, :null, "nil"], do: {:ok, nil}
  defp validate_optional_string(s) when is_binary(s), do: {:ok, s}
  defp validate_optional_string(_), do: {:error, :expected_string}

  defp maybe_gunzip(<<0x1F, 0x8B, _::binary>> = compressed) do
    {:ok, :zlib.gunzip(compressed)}
  rescue
    error -> {:error, {:invalid_gzip, error}}
  end

  defp maybe_gunzip(raw) when is_binary(raw), do: {:ok, raw}

  defp decode_json(raw) do
    {:ok, :json.decode(raw)}
  rescue
    error -> {:error, {:invalid_json, error}}
  end
end
