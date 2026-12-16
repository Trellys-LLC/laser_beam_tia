defmodule LaserBeamTia.Recorder.Counters do
  @moduledoc false

  alias LaserBeamTia.Identifiers

  # Matches all BEAM compiler-generated synthetic helpers: anonymous functions
  # (`-unzip/1-anonymous-4-`, `-foo/2-fun-0-`), lifted comprehensions (`-lc`, `-bc`, `-mc`, `-lbc`),
  # SSA/core-fold lifted loops (`-take_random/2-lists^foldl/2-1-`), and inlined helpers.
  @anon_helper_re ~r/^-(?:inlined-)?(.+?)\/(\d+)-/
  @ignored_meta_funs [
    {:__info__, 1},
    {:__mock_for__, 0},
    {:behaviour_info, 1},
    {:module_info, 0},
    {:module_info, 1}
  ]

  @type backend :: :function_counters | :call_count

  @typedoc """
  `{hit_modules, hit_functions, opaque_modules}`. `opaque_modules` is the subset of `hit_modules`
  whose counters could not be read, so the functions the unit ran in them are unknown.
  """
  @type harvest :: {[module()], [String.t()], [module()]}

  @doc "Returns whether OTP 27+ native JIT `:function_counters` coverage is supported."
  @spec function_counters_supported?() :: boolean()
  def function_counters_supported? do
    cond do
      function_exported?(:code, :coverage_support, 0) ->
        :code.coverage_support() == true

      function_exported?(:code, :set_coverage_mode, 1) and
          function_exported?(:code, :get_coverage, 2) ->
        :erlang.system_info(:emu_flavor) == :jit

      true ->
        false
    end
  end

  @doc "Enables OTP 27+ `:function_counters` coverage mode prior to application startup."
  @spec enable_coverage_mode() :: :ok
  def enable_coverage_mode do
    if function_counters_supported?() do
      :code.set_coverage_mode(:function_counters)
    end

    :ok
  end

  @doc "Selects the coverage counter backend."
  @spec choose_backend(:auto | backend()) :: backend()
  def choose_backend(:function_counters), do: :function_counters
  def choose_backend(:call_count), do: :call_count

  def choose_backend(:auto) do
    if function_counters_supported?(), do: :function_counters, else: :call_count
  end

  @doc "Attaches counters to `app_mods` and resets global coverage mode to `:none` afterwards."
  @spec enable(backend(), [module()]) :: :ok
  def enable(:function_counters, app_mods) do
    with_coverage_mode(fn -> Enum.each(app_mods, &attach_function_counters/1) end)
  end

  def enable(:call_count, app_mods) do
    Enum.each(app_mods, fn mod ->
      _ = :code.ensure_loaded(mod)
      attach_call_count(mod)
    end)
  end

  @doc """
  Resets counters for `app_mods` in place without tearing down coverage, and attaches counters
  again to modules that lost them since the last reset (deleted, reloaded, or copied by Mimic).
  """
  @spec reset(backend(), [module()]) :: :ok
  def reset(:function_counters, app_mods) do
    case Enum.reject(app_mods, &reset_function_counters/1) do
      [] -> :ok
      detached -> with_coverage_mode(fn -> Enum.each(detached, &attach_function_counters/1) end)
    end
  end

  def reset(:call_count, app_mods) do
    Enum.each(app_mods, &attach_call_count/1)
  end

  @doc "Disables counters for `app_mods`."
  @spec disable(backend(), [module()]) :: :ok
  def disable(:function_counters, _app_mods) do
    :code.set_coverage_mode(:none)
    :ok
  end

  def disable(:call_count, app_mods) do
    for mod <- app_mods, counted <- Enum.uniq([mod, counted_module(mod)]) do
      :erlang.trace_pattern({counted, :_, :_}, false, [:call_count])
    end

    :ok
  end

  @doc """
  Harvests executed modules and normalized `\"Mod.fun/arity\"` strings.

  A module whose counters cannot be read was deleted, reloaded, or replaced by a mocking library
  since the last reset, so the unit may have run any of its functions. It is returned in both
  `hit_modules` and `opaque_modules`, and the selector treats every change to it as a hit.

  Under `:call_count` fallback, returns `[]` for functions (module-only) because
  `mod.__info__(:functions)` omits private `defp` functions; returning `[]` makes
  `LaserBeamTia.Selector` fail closed to whole-module matching instead of missing `defp` edits.
  """
  @spec harvest(backend(), [module()]) :: harvest()
  def harvest(:function_counters, app_mods) do
    Enum.reduce(app_mods, {[], [], []}, fn mod, {mods, funs, opaque} = acc ->
      case read_function_counters(counted_module(mod)) do
        {:ok, []} ->
          acc

        {:ok, called} ->
          mod_str = Identifiers.module_name(mod)
          {[mod | mods], Enum.flat_map(called, &normalize_mfa(mod_str, &1)) ++ funs, opaque}

        :error ->
          {[mod | mods], funs, [mod | opaque]}
      end
    end)
  end

  def harvest(:call_count, app_mods) do
    Enum.reduce(app_mods, {[], [], []}, fn mod, {mods, funs, opaque} = acc ->
      case call_count_status(counted_module(mod)) do
        :called -> {[mod | mods], funs, opaque}
        :not_called -> acc
        :untraced -> {[mod | mods], funs, [mod | opaque]}
      end
    end)
  end

  # Mimic (https://hex.pm/packages/mimic, 1.x and 2.x) copies a module lazily on its first stub: it
  # recompiles the real code as `<Mod>.Mimic.Original.Module` and replaces `Mod` with a proxy that
  # exports `__mimic_info__/0`. The real code, private functions included, runs in the renamed
  # module, so counters are attached to and read from that module and reported as `Mod`.
  defp counted_module(mod) do
    if function_exported?(mod, :__mimic_info__, 0),
      do: :"#{mod}.Mimic.Original.Module",
      else: mod
  end

  # Already-loaded app modules retain their native JIT counters after switching back to :none,
  # while dynamically compiled test/mock modules stop allocating asmjit coverage blocks
  # (preventing OTP 28 asmjit JitAllocator assertion aborts on 4,000+ module suites).
  defp with_coverage_mode(fun) do
    :code.set_coverage_mode(:function_counters)

    try do
      fun.()
    after
      :code.set_coverage_mode(:none)
    end

    :ok
  end

  defp attach_function_counters(mod) do
    counted = counted_module(mod)

    cond do
      loaded_with_function_counters?(counted) -> safe_reset_coverage(counted)
      counted != mod -> load_mimic_original(mod, counted)
      true -> load_from_disk(mod)
    end
  end

  # Reloads `mod` from its `.beam` file so it gets counters. When the loaded code differs from the
  # file, a mocking library replaced it and reloading would undo the mock: the module stays without
  # counters and harvests as opaque.
  defp load_from_disk(mod) do
    with {^mod, binary, file} <- :code.get_object_code(mod),
         true <- not :erlang.module_loaded(mod) or same_code?(mod, binary) do
      # Soft-purge any stale old code first so loading does not fail with `{:error, :not_purged}`
      # when a module was already reloaded earlier in the VM.
      _ = :code.soft_purge(mod)
      _ = :code.load_binary(mod, file, binary)
    end

    :ok
  end

  defp same_code?(mod, binary) do
    case :beam_lib.md5(binary) do
      {:ok, {^mod, md5}} -> mod.module_info(:md5) == md5
      _ -> false
    end
  end

  # Mimic loads the renamed module while coverage mode is `:none`, so it has no counters. Build it
  # again the way Mimic does (rename the module in the abstract code of `mod`'s `.beam` file and
  # compile it with the same options) and load it with counters. The proxy calls the renamed module
  # by name, so later calls run the new code.
  defp load_mimic_original(mod, original) do
    with {^mod, beam, _file} <- :code.get_object_code(mod),
         {:ok, {^mod, [abstract_code: {:raw_abstract_v1, forms}, compile_info: info]}} <-
           :beam_lib.chunks(beam, [:abstract_code, :compile_info]),
         {:ok, binary} <- compile_renamed(forms, original, Keyword.get(info, :options, [])) do
      _ = :code.soft_purge(original)
      _ = :code.load_binary(original, ~c"", binary)
    end

    :ok
  end

  defp compile_renamed(forms, name, options) do
    forms =
      Enum.map(forms, fn
        {:attribute, line, :module, {_old, vars}} -> {:attribute, line, :module, {name, vars}}
        {:attribute, line, :module, _old} -> {:attribute, line, :module, name}
        form -> form
      end)

    case :compile.forms(forms, [:return_errors, :debug_info | options -- [:from_core]]) do
      {:ok, ^name, binary} -> {:ok, binary}
      {:ok, ^name, binary, _warnings} -> {:ok, binary}
      error -> error
    end
  end

  defp loaded_with_function_counters?(mod) do
    if function_exported?(:code, :get_coverage_mode, 1) do
      try do
        :code.get_coverage_mode(mod) == :function_counters
      rescue
        _ -> false
      end
    else
      case safe_get_coverage(mod) do
        {:ok, [{_fa, count} | _]} -> is_integer(count)
        {:ok, []} -> true
        _ -> false
      end
    end
  end

  defp reset_function_counters(mod) do
    :code.reset_coverage(counted_module(mod))
    true
  rescue
    _ -> false
  end

  defp safe_reset_coverage(mod) do
    :code.reset_coverage(mod)
  rescue
    _ -> :ok
  end

  defp read_function_counters(mod) do
    case safe_get_coverage(mod) do
      {:ok, list} -> {:ok, for({fa, count} <- list, is_integer(count) and count > 0, do: fa)}
      :error -> :error
    end
  end

  defp attach_call_count(mod) do
    # `true` also zeroes the counters of functions that are already counted.
    :erlang.trace_pattern({counted_module(mod), :_, :_}, true, [:call_count])
    :ok
  end

  defp call_count_status(mod) do
    if :erlang.module_loaded(mod) do
      counts =
        for {f, a} = fa <- mod.module_info(:functions),
            fa not in @ignored_meta_funs,
            do: call_count(mod, f, a)

      cond do
        Enum.any?(counts, &(is_integer(&1) and &1 > 0)) -> :called
        :untraced in counts -> :untraced
        true -> :not_called
      end
    else
      :untraced
    end
  end

  defp call_count(mod, fun, arity) do
    case :erlang.trace_info({mod, fun, arity}, :call_count) do
      {:call_count, n} when is_integer(n) -> n
      _ -> :untraced
    end
  end

  defp safe_get_coverage(mod) do
    {:ok, :code.get_coverage(:function, mod)}
  rescue
    _ -> :error
  end

  defp normalize_mfa(_mod_str, fa) when fa in @ignored_meta_funs, do: []

  defp normalize_mfa(mod_str, {fun, arity}) when is_atom(fun) and is_integer(arity) do
    fun_str = Atom.to_string(fun)

    case Regex.run(@anon_helper_re, fun_str) do
      [_, parent_fun, parent_arity] ->
        ["#{mod_str}.#{parent_fun}/#{parent_arity}"]

      nil ->
        ["#{mod_str}.#{fun_str}/#{arity}"]
    end
  end
end
