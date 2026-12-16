defmodule LaserBeamTia.DiffClassifier.ConfigDiff do
  @moduledoc false

  alias LaserBeamTia.DiffClassifier.AstHelpers
  alias LaserBeamTia.Identifiers

  @type result :: {:ok, [String.t()]} | {:fallback, String.t()}

  @doc """
  Diffs two versions of a `config/*.exs` file at the AST level.

  - Pure comment/formatting edits (identical ASTs) emit `{:ok, []}` with no fallback.
  - Untouched `import_config` lines do not force a fallback; adding, removing, or editing an
    `import_config` call fails closed.
  - Provably non-`:test` `config_env()` guards without an `else` branch (`if config_env() == :prod`,
    `if config_env() == :dev`, `if config_env() != :test`, `if config_env() in [:dev, :prod]`,
    `unless config_env() == :test`) are skipped so prod/dev-only edits in `config/runtime.exs` do
    not force test fallbacks. Any `if`/`unless` with an `else` branch or a `:test`/unknown guard
    still fails closed as opaque.
  - Any change to other opaque statements (`if`/`case`/`cond`, `Application.put_env`,
    `System.put_env`, `Logger.configure`, dynamic keyword lists, destructuring bindings) fails
    closed even if a normal `config` key also changed in the same diff.
  - Tracks ordered variable bindings so multi-hop bindings and variable rebinding swaps
    invalidate every dependent key accurately.
  """
  @spec diff(String.t(), String.t(), String.t()) :: result()
  def diff(file, before_src, after_src) do
    with {:ok, before_ast} <- parse_source(before_src),
         {:ok, after_ast} <- parse_source(after_src) do
      if before_ast == after_ast do
        {:ok, []}
      else
        compare_snapshots(file, snapshot_ast(before_ast), snapshot_ast(after_ast))
      end
    else
      :error -> {:fallback, "config parse error: #{file}"}
    end
  end

  @doc "Extracts `%{config_key => fingerprint}` from a single `config/*.exs` source string."
  @spec extract_entries(String.t()) ::
          {:ok, %{String.t() => String.t()}} | {:fallback, String.t()}
  def extract_entries(source) when is_binary(source) do
    case parse_source(source) do
      {:ok, ast} ->
        snap = snapshot_ast(ast)

        cond do
          snap.imports != [] ->
            {:fallback, "import_config present"}

          snap.opaque != [] ->
            {:fallback, "opaque config statements present"}

          true ->
            {:ok, Map.new(snap.keys, fn {k, fps} -> {k, Enum.join(fps, "\n")} end)}
        end

      :error ->
        {:fallback, "config parse error"}
    end
  end

  defp compare_snapshots(file, before_snap, after_snap) do
    cond do
      before_snap.imports != after_snap.imports ->
        {:fallback, "import_config changed: #{file}"}

      before_snap.opaque != after_snap.opaque ->
        {:fallback, "opaque config change: #{file}"}

      true ->
        changed_keys =
          MapSet.union(
            MapSet.new(Map.keys(before_snap.keys)),
            MapSet.new(Map.keys(after_snap.keys))
          )
          |> Enum.filter(fn key ->
            Map.get(before_snap.keys, key) != Map.get(after_snap.keys, key)
          end)
          |> Enum.sort()

        {:ok, changed_keys}
    end
  end

  defp parse_source(""), do: {:ok, {:__block__, [], []}}

  defp parse_source(src) when is_binary(src) do
    case Code.string_to_quoted(src) do
      {:ok, ast} -> {:ok, strip_meta(ast)}
      {:error, _} -> :error
    end
  end

  defp snapshot_ast(ast) do
    initial = %{keys: %{}, imports: [], opaque: [], bindings: %{}, epoch: 0}

    ast
    |> AstHelpers.unwrap_block()
    |> Enum.reduce(initial, &walk_stmt/2)
  end

  defp walk_stmt({:import, _, [{:__aliases__, _, [:Config]}]}, acc), do: acc
  defp walk_stmt({:import, _, [{:__aliases__, _, [:Mix, :Config]}]}, acc), do: acc

  defp walk_stmt({:import_config, _, _} = node, acc) do
    %{acc | imports: acc.imports ++ [Macro.to_string(node)], epoch: acc.epoch + 1}
  end

  defp walk_stmt({{:., _, [{:__aliases__, _, [:Config]}, :import_config]}, _, _} = node, acc) do
    %{acc | imports: acc.imports ++ [Macro.to_string(node)], epoch: acc.epoch + 1}
  end

  defp walk_stmt({:=, _, [{var, _, ctx}, rhs]}, acc) when is_atom(var) and is_atom(ctx) do
    fp = fingerprint_expr(rhs, acc.bindings)
    %{acc | bindings: Map.put(acc.bindings, var, fp)}
  end

  defp walk_stmt({:config, _, args} = node, acc) when is_list(args) do
    record_config_call(args, node, acc)
  end

  defp walk_stmt({{:., _, [{:__aliases__, _, [:Config]}, :config]}, _, args} = node, acc)
       when is_list(args) do
    record_config_call(args, node, acc)
  end

  defp walk_stmt({form, _, [cond_ast, clauses]} = node, acc)
       when form in [:if, :unless] and is_list(clauses) do
    if non_test_only_guard?(form, cond_ast, clauses) do
      acc
    else
      fp = fingerprint_expr(node, acc.bindings)
      %{acc | opaque: acc.opaque ++ [fp]}
    end
  end

  defp walk_stmt(node, acc) do
    # Any conditional (`if`/`case`/`cond`), destructuring assignment, `Application.put_env`,
    # `System.put_env`, `Logger.configure`, etc. is recorded in `opaque` so editing it ALWAYS
    # fails closed even when another `config` key changed in the same commit.
    fp = fingerprint_expr(node, acc.bindings)
    %{acc | opaque: acc.opaque ++ [fp]}
  end

  defp non_test_only_guard?(form, cond_ast, clauses) do
    not Keyword.has_key?(clauses, :else) and eval_test_env_guard(form, cond_ast) == :always_false
  end

  defp eval_test_env_guard(:if, cond_ast), do: eval_test_env_cond(cond_ast)

  defp eval_test_env_guard(:unless, cond_ast) do
    case eval_test_env_cond(cond_ast) do
      :always_true -> :always_false
      :always_false -> :always_true
      :unknown -> :unknown
    end
  end

  defp eval_test_env_cond({op, _, [lhs, rhs]}) when op in [:==, :===] do
    case extract_config_env_literal(lhs, rhs) do
      {:ok, :test} -> :always_true
      {:ok, _other} -> :always_false
      :unknown -> :unknown
    end
  end

  defp eval_test_env_cond({op, _, [lhs, rhs]}) when op in [:!=, :!==] do
    case extract_config_env_literal(lhs, rhs) do
      {:ok, :test} -> :always_false
      {:ok, _other} -> :always_true
      :unknown -> :unknown
    end
  end

  defp eval_test_env_cond({:in, _, [lhs, list]}) when is_list(list) do
    if config_env_call?(lhs) and Enum.all?(list, &is_atom/1) do
      if :test in list, do: :always_true, else: :always_false
    else
      :unknown
    end
  end

  defp eval_test_env_cond(_), do: :unknown

  defp extract_config_env_literal(lhs, rhs) do
    cond do
      config_env_call?(lhs) and is_atom(rhs) -> {:ok, rhs}
      config_env_call?(rhs) and is_atom(lhs) -> {:ok, lhs}
      true -> :unknown
    end
  end

  defp config_env_call?({:config_env, _, []}), do: true
  defp config_env_call?({{:., _, [{:__aliases__, _, [:Config]}, :config_env]}, _, []}), do: true
  defp config_env_call?(_), do: false

  defp record_config_call([app, key, val], _node, acc) when is_atom(app) do
    entry_key = Identifiers.config_key(app, extract_key_name(key))
    fp = fingerprint_expr(val, acc.bindings)
    put_key_fp(acc, entry_key, fp)
  end

  defp record_config_call([app, kw], node, acc) when is_atom(app) and is_list(kw) do
    case extract_kw_entries(kw) do
      {:ok, pairs} ->
        Enum.reduce(pairs, acc, fn {k, v}, inner ->
          entry_key = Identifiers.config_key(app, k)
          fp = fingerprint_expr(v, inner.bindings)
          put_key_fp(inner, entry_key, fp)
        end)

      :opaque ->
        %{acc | opaque: acc.opaque ++ [fingerprint_expr(node, acc.bindings)]}
    end
  end

  defp record_config_call(_args, node, acc) do
    %{acc | opaque: acc.opaque ++ [fingerprint_expr(node, acc.bindings)]}
  end

  defp extract_kw_entries(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      {k, v}, {:ok, acc} ->
        {:cont, {:ok, [{extract_key_name(k), v} | acc]}}

      _other, _acc ->
        {:halt, :opaque}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :opaque -> :opaque
    end
  end

  defp put_key_fp(acc, key, fp) do
    tagged = "epoch=#{acc.epoch}:" <> fp
    updated = Map.update(acc.keys, key, [tagged], &(&1 ++ [tagged]))
    %{acc | keys: updated}
  end

  defp fingerprint_expr(expr, bindings) do
    refs = referenced_vars(expr)

    dep_fps =
      refs
      |> Enum.filter(&Map.has_key?(bindings, &1))
      |> Enum.map(fn var -> "#{var}=#{Map.fetch!(bindings, var)}" end)

    base = Macro.to_string(expr)
    if dep_fps == [], do: base, else: base <> " | " <> Enum.join(dep_fps, "; ")
  end

  defp referenced_vars(ast) do
    {_, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {var, _, ctx} = node, acc when is_atom(var) and is_atom(ctx) ->
          {node, MapSet.put(acc, var)}

        node, acc ->
          {node, acc}
      end)

    vars |> MapSet.to_list() |> Enum.sort()
  end

  defp extract_key_name({:__aliases__, _, parts}) do
    case AstHelpers.resolve_alias(parts, []) do
      {:ok, full} -> Enum.join(full, ".")
      :skip -> Macro.to_string({:__aliases__, [], parts})
    end
  end

  defp extract_key_name(atom) when is_atom(atom), do: Identifiers.module_name(atom)
  defp extract_key_name(other), do: Macro.to_string(other)

  defp strip_meta(ast) do
    Macro.prewalk(ast, fn
      {form, _meta, args} -> {form, [], args}
      other -> other
    end)
  end
end
