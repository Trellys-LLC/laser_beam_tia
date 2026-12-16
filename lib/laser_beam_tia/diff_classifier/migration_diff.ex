defmodule LaserBeamTia.DiffClassifier.MigrationDiff do
  @moduledoc false

  alias LaserBeamTia.{Identifiers, SqlTables}

  @type result :: {:ok, [String.t()]} | :dynamic_fallback

  @max_depth 4
  @ignored_attrs MapSet.new([
                   :moduledoc,
                   :doc,
                   :docp,
                   :typedoc,
                   :spec,
                   :type,
                   :typep,
                   :opaque,
                   :impl,
                   :behaviour,
                   :behavior,
                   :compile,
                   :disable_ddl_transaction,
                   :disable_migration_lock
                 ])

  @doc """
  Extracts referenced database table names from an Ecto migration file (`priv/*/migrations/*.exs`
  or AshPostgres `priv/*/tenant_migrations/*.exs`).

  Statically resolves literal `~S`/`~s` sigils, single-assignment module attributes (`@attr`),
  string concatenation/interpolation of static values, and single-file private helper (`defp`)
  calls whose arguments are statically known.

  Returns `:dynamic_fallback` if the migration cannot be parsed, extracts zero tables, or contains
  genuinely dynamic SQL (`execute/1,2` with runtime expressions), dynamic `table(var)`, or
  `repo().query`/`query!` calls.
  """
  @spec extract_tables(String.t()) :: result()
  def extract_tables(source) when is_binary(source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} -> walk_migration_ast(ast)
      {:error, _} -> :dynamic_fallback
    end
  end

  def extract_tables(_), do: :dynamic_fallback

  defp walk_migration_ast(ast) do
    env = build_module_env(ast)
    roots = entry_roots(ast)

    {tables, dynamic?} =
      Enum.reduce(roots, {[], false}, fn root, state ->
        walk_node(root, env, state)
      end)

    cond do
      dynamic? -> :dynamic_fallback
      tables == [] -> :dynamic_fallback
      true -> {:ok, Identifiers.sort_uniq(tables)}
    end
  end

  defp entry_roots(ast) do
    case collect_public_defs(ast) do
      [] -> [ast]
      defs -> defs
    end
  end

  defp collect_public_defs(ast) do
    {_ast, defs} =
      Macro.prewalk(ast, [], fn
        {:def, _, [_head, [do: body]]} = node, acc -> {node, [body | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(defs)
  end

  defp build_module_env(ast) do
    body_stmts = module_body_statements(ast)
    attrs = collect_static_attrs(body_stmts)
    {inline_defps, raw_defps} = collect_defps(body_stmts)

    %{
      attrs: attrs,
      inline_defps: inline_defps,
      raw_defps: raw_defps,
      vars: %{},
      depth: 0
    }
  end

  defp module_body_statements({:defmodule, _, [_name, [do: {:__block__, _, stmts}]]}), do: stmts
  defp module_body_statements({:defmodule, _, [_name, [do: stmt]]}), do: [stmt]
  defp module_body_statements({:__block__, _, stmts}), do: stmts
  defp module_body_statements(other), do: [other]

  defp collect_static_attrs(stmts) do
    Enum.reduce(stmts, %{}, fn
      {:@, _, [{name, _, [val_ast]}]}, acc when is_atom(name) ->
        if MapSet.member?(@ignored_attrs, name) do
          acc
        else
          put_static_attr(acc, name, val_ast)
        end

      _, acc ->
        acc
    end)
    |> Map.reject(fn {_k, v} -> v == :ambiguous end)
  end

  defp put_static_attr(acc, name, val_ast) do
    if Map.has_key?(acc, name) do
      Map.put(acc, name, :ambiguous)
    else
      tmp_env = %{attrs: acc, inline_defps: %{}, raw_defps: %{}, vars: %{}, depth: 0}

      case eval_static_value(val_ast, tmp_env) do
        {:ok, val} -> Map.put(acc, name, val)
        :dynamic -> Map.put(acc, name, :ambiguous)
      end
    end
  end

  defp collect_defps(stmts) do
    clauses_by_key =
      Enum.reduce(stmts, %{}, fn
        {:defp, _, [head, [do: body]]}, acc ->
          case extract_defp_signature(head) do
            {:ok, key, params} ->
              Map.update(acc, key, [{:simple, params, body}], &[{:simple, params, body} | &1])

            {:raw, key} ->
              Map.update(acc, key, [{:raw, body}], &[{:raw, body} | &1])

            :skip ->
              acc
          end

        _, acc ->
          acc
      end)

    Enum.reduce(clauses_by_key, {%{}, %{}}, fn {key, clauses}, {inline_acc, raw_acc} ->
      bodies = Enum.map(clauses, &elem(&1, tuple_size(&1) - 1))
      raw_acc = Map.put(raw_acc, key, bodies)

      inline_acc =
        case clauses do
          [{:simple, params, body}] -> Map.put(inline_acc, key, {params, body})
          _ -> inline_acc
        end

      {inline_acc, raw_acc}
    end)
  end

  defp extract_defp_signature({:when, _, [inner, _guard]}) do
    case inner do
      {fun, _, args} when is_atom(fun) and is_list(args) -> {:raw, {fun, length(args)}}
      {fun, _, nil} when is_atom(fun) -> {:raw, {fun, 0}}
      _ -> :skip
    end
  end

  defp extract_defp_signature({fun, _, nil}) when is_atom(fun), do: {:ok, {fun, 0}, []}

  defp extract_defp_signature({fun, _, args}) when is_atom(fun) and is_list(args) do
    case plain_var_params(args) do
      {:ok, params} -> {:ok, {fun, length(args)}, params}
      :non_var -> {:raw, {fun, length(args)}}
    end
  end

  defp extract_defp_signature(_), do: :skip

  defp plain_var_params(args) do
    Enum.reduce_while(args, {:ok, []}, fn
      {var, _, ctx}, {:ok, acc} when is_atom(var) and is_atom(ctx) ->
        {:cont, {:ok, [var | acc]}}

      _, _ ->
        {:halt, :non_var}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :non_var -> :non_var
    end
  end

  defp walk_node(ast, env, state) do
    {_ast, next_state} =
      Macro.prewalk(ast, state, fn node, {acc, dyn} ->
        classify_node(node, env, acc, dyn)
      end)

    next_state
  end

  defp classify_node({:table, _, [name_ast | _]} = node, env, acc, dyn) do
    case eval_static_name(name_ast, env) do
      {:ok, name} -> {node, {[name | acc], dyn}}
      :dynamic -> {node, {acc, true}}
    end
  end

  defp classify_node({kind, _, [name_ast | _]} = node, env, acc, dyn)
       when kind in [:index, :unique_index, :constraint] do
    case eval_static_name(name_ast, env) do
      {:ok, name} -> {node, {[name | acc], dyn}}
      :dynamic -> {node, {acc, true}}
    end
  end

  defp classify_node({:execute, _, args} = node, env, acc, dyn) when is_list(args) do
    case eval_all_static_strings(args, env) do
      {:ok, sqls} ->
        extracted = Enum.flat_map(sqls, &SqlTables.extract/1)
        # Returning `nil` stops prewalk from descending into `args` and re-visiting
        # helper calls we already resolved as SQL strings.
        {nil, {extracted ++ acc, dyn}}

      :dynamic ->
        {node, {acc, true}}
    end
  end

  defp classify_node({{:., _, [_repo, fun]}, _, _args} = node, _env, acc, _dyn)
       when fun in [:query, :query!] do
    {node, {acc, true}}
  end

  defp classify_node({fun, _, args} = node, env, acc, dyn)
       when is_atom(fun) and (is_list(args) or is_nil(args)) do
    arg_list = args || []
    key = {fun, length(arg_list)}

    cond do
      Map.has_key?(env.inline_defps, key) ->
        walk_inline_defp(key, arg_list, env, acc, dyn)

      Map.has_key?(env.raw_defps, key) ->
        walk_raw_defps(key, env, acc, dyn)

      true ->
        {node, {acc, dyn}}
    end
  end

  defp classify_node(node, _env, acc, dyn), do: {node, {acc, dyn}}

  defp walk_inline_defp(key, arg_list, env, acc, dyn) do
    {params, body} = Map.fetch!(env.inline_defps, key)

    with true <- env.depth < @max_depth,
         {:ok, values} <- eval_all_static_values(arg_list, env) do
      bound = Map.new(Enum.zip(params, values))
      next_env = %{env | vars: bound, depth: env.depth + 1}
      {nil, walk_node(body, next_env, {acc, dyn})}
    else
      _ ->
        if env.depth < @max_depth do
          walk_raw_defps(key, env, acc, dyn)
        else
          {nil, {acc, true}}
        end
    end
  end

  defp walk_raw_defps(key, env, acc, dyn) do
    if env.depth < @max_depth do
      bodies = Map.fetch!(env.raw_defps, key)
      next_env = %{env | vars: %{}, depth: env.depth + 1}

      next_state =
        Enum.reduce(bodies, {acc, dyn}, fn body, st ->
          walk_node(body, next_env, st)
        end)

      {nil, next_state}
    else
      {nil, {acc, true}}
    end
  end

  defp eval_static_name(ast, env) do
    case eval_static_value(ast, env) do
      {:ok, bin} when is_binary(bin) ->
        {:ok, String.downcase(bin)}

      {:ok, atom} when is_atom(atom) and atom not in [nil, true, false] ->
        {:ok, atom |> Atom.to_string() |> String.downcase()}

      _ ->
        :dynamic
    end
  end

  defp eval_all_static_strings(asts, env) do
    Enum.reduce_while(asts, {:ok, []}, fn ast, {:ok, acc} ->
      case eval_static_string(ast, env) do
        {:ok, str} -> {:cont, {:ok, [str | acc]}}
        :dynamic -> {:halt, :dynamic}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :dynamic -> :dynamic
    end
  end

  defp eval_all_static_values(asts, env) do
    Enum.reduce_while(asts, {:ok, []}, fn ast, {:ok, acc} ->
      case eval_static_value(ast, env) do
        {:ok, val} -> {:cont, {:ok, [val | acc]}}
        :dynamic -> {:halt, :dynamic}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      :dynamic -> :dynamic
    end
  end

  defp eval_static_string(ast, env) do
    case eval_static_value(ast, env) do
      {:ok, bin} when is_binary(bin) -> {:ok, bin}
      {:ok, atom} when is_atom(atom) -> {:ok, Atom.to_string(atom)}
      {:ok, int} when is_integer(int) -> {:ok, Integer.to_string(int)}
      _ -> :dynamic
    end
  end

  defp eval_static_value(bin, _env) when is_binary(bin), do: {:ok, bin}
  defp eval_static_value(atom, _env) when is_atom(atom), do: {:ok, atom}
  defp eval_static_value(int, _env) when is_integer(int), do: {:ok, int}

  defp eval_static_value(list, env) when is_list(list) do
    eval_all_static_values(list, env)
  end

  defp eval_static_value({:sigil_S, _, [{:<<>>, _, [bin]}, _]}, _env) when is_binary(bin) do
    {:ok, bin}
  end

  defp eval_static_value({:sigil_s, _, [{:<<>>, _, parts}, _]}, env) when is_list(parts) do
    eval_interpolation_parts(parts, env)
  end

  defp eval_static_value({:<<>>, _, parts}, env) when is_list(parts) do
    eval_interpolation_parts(parts, env)
  end

  defp eval_static_value({:<>, _, [left, right]}, env) do
    with {:ok, l} <- eval_static_string(left, env),
         {:ok, r} <- eval_static_string(right, env) do
      {:ok, l <> r}
    else
      _ -> :dynamic
    end
  end

  defp eval_static_value({:@, _, [{name, _, nil}]}, env) when is_atom(name) do
    case Map.fetch(env.attrs, name) do
      {:ok, val} -> {:ok, val}
      :error -> :dynamic
    end
  end

  defp eval_static_value({var, _, ctx}, env) when is_atom(var) and is_atom(ctx) do
    case Map.fetch(env.vars, var) do
      {:ok, val} -> {:ok, val}
      :error -> eval_inline_defp(var, [], env)
    end
  end

  defp eval_static_value(
         {{:., _, [{:__aliases__, _, [:Enum]}, :join]}, _, [list_ast, sep_ast]},
         env
       ) do
    with {:ok, list} when is_list(list) <- eval_static_value(list_ast, env),
         {:ok, sep} <- eval_static_string(sep_ast, env),
         true <- Enum.all?(list, &(is_binary(&1) or is_atom(&1) or is_integer(&1))) do
      {:ok, Enum.map_join(list, sep, &to_string/1)}
    else
      _ -> :dynamic
    end
  end

  defp eval_static_value({fun, _, args}, env) when is_atom(fun) and is_list(args) do
    eval_inline_defp(fun, args, env)
  end

  defp eval_static_value(_other, _env), do: :dynamic

  defp eval_inline_defp(fun, arg_list, env) do
    key = {fun, length(arg_list)}

    with true <- env.depth < @max_depth,
         {:ok, {params, body}} <- Map.fetch(env.inline_defps, key),
         {:ok, values} <- eval_all_static_values(arg_list, env) do
      bound = Map.new(Enum.zip(params, values))
      next_env = %{env | vars: bound, depth: env.depth + 1}
      eval_static_value(body, next_env)
    else
      _ -> :dynamic
    end
  end

  defp eval_interpolation_parts(parts, env) do
    Enum.reduce_while(parts, {:ok, []}, fn
      bin, {:ok, acc} when is_binary(bin) ->
        {:cont, {:ok, [bin | acc]}}

      {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [inner]}, {:binary, _, _}]}, {:ok, acc} ->
        case eval_static_string(inner, env) do
          {:ok, s} -> {:cont, {:ok, [s | acc]}}
          :dynamic -> {:halt, :dynamic}
        end

      _, _ ->
        {:halt, :dynamic}
    end)
    |> case do
      {:ok, rev} -> {:ok, rev |> Enum.reverse() |> IO.iodata_to_binary()}
      :dynamic -> :dynamic
    end
  end
end
