defmodule LaserBeamTia.DiffClassifier do
  @moduledoc """
  Classifies a list of changed repository file paths into deterministic runtime/compile-time
  dependency signals (or a fail-closed full-suite fallback reason):

  - **Global fallback files** (`mix.exs`, `mix.lock`, `.github/workflows/*`, `test_helper.exs`,
    `test/support/*.exs`, `priv/*/structure.sql`, Erlang/NIF sources, or custom `:fallback_paths`)
    trigger a full test run.
  - **`config/*.exs` & `apps/*/config/*.exs`** are AST-diffed via `ConfigDiff` so editing a single
    key only triggers tests that read that key, pure comment edits trigger zero fallbacks, and
    edited `import_config` or opaque control flow safely falls back.
  - **`priv/*/migrations/*.exs` & `priv/*/tenant_migrations/*.exs`** extract affected SQL tables
    via `MigrationDiff`, falling back on dynamic/interpolated SQL.
  - **`.ex` source files** are AST-diffed via `FunctionDiff` (narrowing pure `def`/`defp` edits to
    exact MFAs while failing closed to whole-module on headers/macros/structs/doctests).
  - **`*_test.exs` files** select themselves directly.
  - **Every changed path** is also recorded in `files` so any test reading that path at runtime
    or via `@external_resource` is selected.
  """

  alias LaserBeamTia.DiffClassifier.{AstHelpers, ConfigDiff, MigrationDiff}
  alias LaserBeamTia.{FunctionDiff, Git, Identifiers}

  @default_fallback_exact [
    "mix.exs",
    "mix.lock",
    ".tool-versions",
    ".mise.toml",
    ".gitlab-ci.yml",
    "test/test_helper.exs"
  ]

  @default_fallback_prefixes [
    ".github/workflows/",
    ".buildkite/",
    ".circleci/",
    "c_src/",
    "src/",
    "native/"
  ]

  @type classification :: %{
          full_fallback_reason: String.t() | nil,
          modules: [String.t()],
          functions: [String.t()],
          config_keys: [String.t()],
          db_tables: [String.t()],
          files: [String.t()],
          test_files: [String.t()],
          changed_files: [String.t()]
        }

  @doc """
  Classifies `changed_files` (repo-relative paths) into concrete dependency signals.

  ## Options
  - `:cwd` — repository root for reading blobs and working-tree files (defaults to `File.cwd!()`).
  - `:base_ref` — git ref for the "before" state (e.g. a resolved `merge-base` SHA); `nil` means
    working-tree-only mode (no before-blobs available).
  - `:head_ref` — git ref for the "after" state (`nil` reads from working tree on disk).
  - `:subdir` — optional monorepo subdirectory prefix (e.g. `"apps/engine"`). Repo-root CI
    fallbacks are checked before scoping paths to `:subdir`.
  - `:fallback_paths` — additional path prefixes or exact filenames that force a full-suite run.
  - `:ignore_fallback_paths` — exact paths or directory prefixes (ending in `"/"`) that are
    exempted from triggering a full-suite fallback (e.g. non-harness data files under `test/` or
    unrelated workflow files). Ignored fallback paths remain in `classification.files` so any test
    reading them at runtime is still selected.
  """
  @spec classify([String.t()], keyword()) :: classification()
  def classify(changed_files, opts \\ []) when is_list(changed_files) do
    cwd = opts |> Keyword.get(:cwd, File.cwd!()) |> Identifiers.canonical_path()
    base_ref = Keyword.get(opts, :base_ref)
    head_ref = Keyword.get(opts, :head_ref)
    subdir = normalize_subdir(Keyword.get(opts, :subdir))
    extra_fallbacks = Keyword.get(opts, :fallback_paths, [])
    ignored_fallbacks = Keyword.get(opts, :ignore_fallback_paths, [])

    # Check repo-root CI/build fallbacks BEFORE scoping to `:subdir` so workflow changes
    # never silently vanish in monorepo mode.
    case repo_root_fallback(changed_files, extra_fallbacks, ignored_fallbacks) do
      reason when is_binary(reason) ->
        fallback_classification(changed_files, reason)

      nil ->
        scoped = scope_files_to_subdir(changed_files, subdir)
        blob_cache = preload_git_blobs(scoped, cwd, base_ref, head_ref, subdir)
        project_cwd = if subdir, do: Path.join(cwd, subdir), else: cwd

        ctx = %{
          project_cwd: project_cwd,
          base_ref: base_ref,
          head_ref: head_ref,
          subdir: subdir,
          extra_fallbacks: extra_fallbacks,
          ignored_fallbacks: ignored_fallbacks,
          blob_cache: blob_cache
        }

        scoped
        |> Enum.reduce_while(empty_classification(scoped), &classify_one(&1, &2, ctx))
        |> finalize_classification()
    end
  end

  @doc "Extracts module, protocol, and impl names defined in Elixir source."
  @spec extract_modules(String.t()) :: [String.t()]
  defdelegate extract_modules(source), to: AstHelpers

  @doc "Diffs two versions of a `config/*.exs` file into changed `\"app:key\"` strings or fallback."
  @spec diff_config_sources(String.t(), String.t(), String.t()) ::
          {:ok, [String.t()]} | {:fallback, String.t()}
  defdelegate diff_config_sources(file, before_src, after_src), to: ConfigDiff, as: :diff

  @doc "Extracts `%{config_key => fingerprint}` from a single `config/*.exs` source string."
  @spec extract_config_entries(String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:fallback, String.t()}
  defdelegate extract_config_entries(source), to: ConfigDiff, as: :extract_entries

  @doc "Extracts SQL table names from an Ecto migration source file."
  @spec extract_migration_tables(String.t()) :: [String.t()]
  def extract_migration_tables(source) do
    case MigrationDiff.extract_tables(source) do
      {:ok, tables} -> tables
      :dynamic_fallback -> []
    end
  end

  defp classify_one(file, acc, ctx) do
    if fallback_ignored?(file, ctx.subdir, ctx.ignored_fallbacks) do
      classify_non_fallback(file, acc, ctx, true)
    else
      case fallback_reason_for(file, ctx.extra_fallbacks) do
        reason when is_binary(reason) ->
          {:halt, %{acc | full_fallback_reason: reason}}

        nil ->
          classify_non_fallback(file, acc, ctx, false)
      end
    end
  end

  defp classify_non_fallback(file, acc, ctx, ignored_fallback?) do
    cond do
      test_file?(file) ->
        {:cont, %{acc | test_files: [file | acc.test_files]}}

      non_test_exs_under_test?(file) and not ignored_fallback? ->
        {:halt, %{acc | full_fallback_reason: "test harness helper changed: #{file}"}}

      elixir_source_file?(file) ->
        classify_elixir_source(acc, file, ctx, ignored_fallback?)

      config_file?(file) ->
        classify_config_file(
          acc,
          file,
          ctx.project_cwd,
          ctx.base_ref,
          ctx.head_ref,
          ctx.subdir,
          ctx.blob_cache
        )

      migration_file?(file) ->
        classify_migration_file(
          acc,
          file,
          ctx.project_cwd,
          ctx.head_ref,
          ctx.subdir,
          ctx.blob_cache
        )

      true ->
        {:cont, acc}
    end
  end

  defp classify_elixir_source(acc, file, ctx, ignored_fallback?) do
    before_src =
      read_file_version(file, ctx.project_cwd, ctx.base_ref, ctx.subdir, ctx.blob_cache)

    after_src = read_file_version(file, ctx.project_cwd, ctx.head_ref, ctx.subdir, ctx.blob_cache)

    case maybe_function_diff(ctx.base_ref, before_src, after_src) do
      {:ok, %{modules: [], functions: funs}} ->
        {:cont, %{acc | functions: funs ++ acc.functions}}

      {:ok, %{modules: mods, functions: funs}} ->
        if test_support_macro_fallback?(file, before_src, after_src, ignored_fallback?) do
          {:halt, %{acc | full_fallback_reason: "test support macro changed: #{file}"}}
        else
          {:cont, %{acc | modules: mods ++ acc.modules, functions: funs ++ acc.functions}}
        end

      :module_fallback ->
        if test_support_macro_fallback?(file, before_src, after_src, ignored_fallback?) do
          {:halt, %{acc | full_fallback_reason: "test support macro changed: #{file}"}}
        else
          mods = AstHelpers.extract_modules(before_src) ++ AstHelpers.extract_modules(after_src)
          {:cont, %{acc | modules: mods ++ acc.modules}}
        end
    end
  end

  defp test_support_macro_fallback?(_file, _before_src, _after_src, true), do: false

  defp test_support_macro_fallback?(file, before_src, after_src, false) do
    under_test_dir?(file) and
      (defines_macro_or_using?(before_src) or defines_macro_or_using?(after_src))
  end

  defp defines_macro_or_using?(""), do: false

  defp defines_macro_or_using?(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} ->
        {_ast, found?} =
          Macro.prewalk(ast, false, fn
            {kind, _, args} = node, _acc
            when kind in [:defmacro, :defmacrop, :using] and is_list(args) ->
              {node, true}

            node, acc ->
              {node, acc}
          end)

        found?

      {:error, _} ->
        true
    end
  end

  defp maybe_function_diff(base_ref, before_src, after_src) when is_binary(base_ref) do
    FunctionDiff.diff_sources(before_src, after_src)
  end

  defp maybe_function_diff(_base_ref, _before_src, _after_src), do: :module_fallback

  defp classify_config_file(acc, file, project_cwd, base_ref, head_ref, subdir, blob_cache) do
    cond do
      # Dev/prod-only config files do not affect `MIX_ENV=test`; still tracked in `files`.
      non_test_env_config?(file) ->
        {:cont, acc}

      not is_binary(base_ref) ->
        {:halt, %{acc | full_fallback_reason: "config changed without base_ref: #{file}"}}

      true ->
        before_src = read_file_version(file, project_cwd, base_ref, subdir, blob_cache)
        after_src = read_file_version(file, project_cwd, head_ref, subdir, blob_cache)

        case ConfigDiff.diff(file, before_src, after_src) do
          {:ok, keys} -> {:cont, %{acc | config_keys: keys ++ acc.config_keys}}
          {:fallback, reason} -> {:halt, %{acc | full_fallback_reason: reason}}
        end
    end
  end

  defp classify_migration_file(acc, file, project_cwd, head_ref, subdir, blob_cache) do
    src = read_file_version(file, project_cwd, head_ref, subdir, blob_cache)

    case MigrationDiff.extract_tables(src) do
      {:ok, tables} ->
        {:cont, %{acc | db_tables: tables ++ acc.db_tables}}

      :dynamic_fallback ->
        {:halt, %{acc | full_fallback_reason: "dynamic or unparseable migration: #{file}"}}
    end
  end

  defp preload_git_blobs(files, cwd, base_ref, head_ref, subdir) do
    refs = Enum.filter([base_ref, head_ref], &is_binary/1)

    if refs == [] do
      %{}
    else
      specs =
        for file <- files,
            needs_source_read?(file),
            git_path = git_rel_path(file, subdir),
            ref <- refs do
          "#{ref}:#{git_path}"
        end

      Git.batch_read_blobs(specs, cwd)
    end
  end

  defp needs_source_read?(file) do
    elixir_source_file?(file) or config_file?(file) or migration_file?(file)
  end

  defp read_file_version(file, project_cwd, nil, _subdir, _blob_cache) do
    case File.read(Path.join(project_cwd, file)) do
      {:ok, content} -> content
      {:error, _} -> ""
    end
  end

  defp read_file_version(file, _project_cwd, ref, subdir, blob_cache) when is_binary(ref) do
    case Map.get(blob_cache, "#{ref}:#{git_rel_path(file, subdir)}") do
      {:ok, content} -> content
      _ -> ""
    end
  end

  defp repo_root_fallback(changed_files, extra_fallbacks, ignored_fallbacks) do
    Enum.find_value(changed_files, fn file ->
      cond do
        matches_path_pattern?(file, ignored_fallbacks) ->
          nil

        ci_config_file?(file) ->
          "global fallback path changed: #{file}"

        matches_path_pattern?(file, extra_fallbacks) ->
          "configured fallback path changed: #{file}"

        true ->
          nil
      end
    end)
  end

  defp ci_config_file?(file) do
    file == ".gitlab-ci.yml" or
      String.starts_with?(file, ".github/workflows/") or
      String.starts_with?(file, ".buildkite/") or
      String.starts_with?(file, ".circleci/")
  end

  defp fallback_reason_for(file, extra_fallbacks) do
    default_fallback_reason(file) ||
      prefix_or_extra_fallback_reason(file, extra_fallbacks)
  end

  defp default_fallback_reason(file) do
    cond do
      file in @default_fallback_exact ->
        "global fallback file changed: #{file}"

      String.ends_with?(file, "/mix.exs") or String.ends_with?(file, "/mix.lock") ->
        "repo-wide file changed: #{file}"

      String.ends_with?(file, "/test_helper.exs") ->
        "test helper changed: #{file}"

      file == "structure.sql" or String.ends_with?(file, "/structure.sql") ->
        "database schema dump changed: #{file}"

      umbrella_native_file?(file) ->
        "native source changed: #{file}"

      true ->
        nil
    end
  end

  defp prefix_or_extra_fallback_reason(file, extra_fallbacks) do
    cond do
      Enum.any?(@default_fallback_prefixes, &String.starts_with?(file, &1)) ->
        "global fallback path changed: #{file}"

      matches_path_pattern?(file, extra_fallbacks) ->
        "configured fallback path changed: #{file}"

      true ->
        nil
    end
  end

  defp umbrella_native_file?(file) do
    String.contains?(file, "/c_src/") or
      String.contains?(file, "/native/") or
      String.ends_with?(file, ".erl") or
      String.ends_with?(file, ".hrl")
  end

  defp fallback_ignored?(_file, _subdir, []), do: false

  defp fallback_ignored?(file, subdir, ignored_fallbacks) do
    matches_path_pattern?(file, ignored_fallbacks) or
      (is_binary(subdir) and matches_path_pattern?(subdir <> "/" <> file, ignored_fallbacks))
  end

  defp matches_path_pattern?(file, patterns) do
    Enum.any?(patterns, fn pattern ->
      file == pattern or (String.ends_with?(pattern, "/") and String.starts_with?(file, pattern))
    end)
  end

  defp scope_files_to_subdir(files, nil), do: files

  defp scope_files_to_subdir(files, subdir) do
    prefix = subdir <> "/"

    files
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.map(&String.replace_prefix(&1, prefix, ""))
  end

  defp normalize_subdir(nil), do: nil
  defp normalize_subdir(""), do: nil
  defp normalize_subdir("."), do: nil
  defp normalize_subdir(subdir), do: String.trim(subdir, "/")

  defp git_rel_path(file, nil), do: file
  defp git_rel_path(file, subdir), do: subdir <> "/" <> file

  defp test_file?(file), do: String.ends_with?(file, "_test.exs")

  defp under_test_dir?(file) do
    String.starts_with?(file, "test/") or String.contains?(file, "/test/")
  end

  defp non_test_exs_under_test?(file) do
    String.ends_with?(file, ".exs") and under_test_dir?(file) and not test_file?(file)
  end

  defp elixir_source_file?(file), do: String.ends_with?(file, ".ex")

  defp config_file?(file) do
    String.ends_with?(file, ".exs") and
      (String.starts_with?(file, "config/") or String.contains?(file, "/config/"))
  end

  defp non_test_env_config?(file) do
    base = Path.basename(file)
    base in ["dev.exs", "prod.exs"]
  end

  defp migration_file?(file) do
    String.ends_with?(file, ".exs") and
      (String.contains?(file, "/migrations/") or String.contains?(file, "/tenant_migrations/"))
  end

  defp empty_classification(files) do
    %{
      full_fallback_reason: nil,
      modules: [],
      functions: [],
      config_keys: [],
      db_tables: [],
      files: files,
      test_files: [],
      changed_files: files
    }
  end

  defp fallback_classification(files, reason) do
    %{empty_classification(files) | full_fallback_reason: reason}
  end

  defp finalize_classification(acc) do
    %{
      acc
      | modules: Identifiers.sort_uniq(acc.modules),
        functions: Identifiers.sort_uniq(acc.functions),
        config_keys: Identifiers.sort_uniq(acc.config_keys),
        db_tables: Identifiers.sort_uniq(acc.db_tables),
        files: Identifiers.sort_uniq(acc.files),
        test_files: Identifiers.sort_uniq(acc.test_files),
        changed_files: Identifiers.sort_uniq(acc.changed_files)
    }
  end
end
