defmodule LaserBeamTia do
  @moduledoc """
  BEAM-native Test Impact Analysis (TIA) for ExUnit — zero runtime dependencies,
  pure Elixir 1.18+ / OTP 27+.

  `LaserBeamTia` captures **seven deterministic runtime and compile-time dependency signals**
  directly inside the BEAM:

  1. **Exact functions & modules executed (`{Module, fun, arity}`)** — OTP 27+ native JIT
     `:code.set_coverage_mode(:function_counters)` paired with fail-closed Elixir AST function
     diffing (`LaserBeamTia.FunctionDiff`), with automatic `:call_count` fallback on non-JIT
     runtimes.
  2. **Compile-time, macro, protocol, `@derive`, and compile-connected dependencies** — reads
     Elixir's `compile.elixir` manifest (single-app or umbrella) to expand changed macros,
     structs, protocols, behaviours, and Ash/Phoenix DSL extensions transitively.
  3. **Compile-time config keys (`Application.compile_env`)** — captured from `compile.elixir`.
  4. **Runtime config keys (`Application` / `:application` env lookups)** — captured via isolated
     OTP 27+ `:trace` sessions with C-level match specs and paired with AST diffing of
     `config/*.exs`.
  5. **Database tables queried** — auto-discovered Ecto Telemetry SQL extraction plus raw
     `Postgrex.{query,query!}` tracing (including AshPostgres UUID/hyphenated tenant schemas),
     paired with AST extraction of `priv/*/migrations/*.exs` and `priv/*/tenant_migrations/*.exs`.
  6. **Compile-time `@external_resource` files** — `.heex` templates, fixtures, `.tsv`, `.json`.
  7. **Runtime files & scripts** — `File.*`, `:file.*`, and `Code.{require_file,eval_file,compile_file}`
     across spawned processes.

  See `Mix.Tasks.Test.Tia`, `Mix.Tasks.LaserBeamTia.Record`, `Mix.Tasks.LaserBeamTia.Merge`, and
  `Mix.Tasks.LaserBeamTia.Select` for CLI usage.
  """

  alias LaserBeamTia.{DiffClassifier, Manifest, Recorder, Selector}

  @version Mix.Project.config()[:version]

  @doc "Returns the `LaserBeamTia` package version."
  @spec version() :: String.t()
  def version, do: @version

  @doc "Delegates to `LaserBeamTia.Recorder.record/2`."
  @spec record(keyword(), (-> result)) :: {result, Recorder.recording()} when result: term()
  defdelegate record(opts, fun), to: Recorder

  @doc "Delegates to `LaserBeamTia.DiffClassifier.classify/2`."
  @spec classify([String.t()], keyword()) :: DiffClassifier.classification()
  defdelegate classify(changed_files, opts \\ []), to: DiffClassifier

  @doc "Delegates to `LaserBeamTia.Selector.select/3`."
  @spec select(Manifest.t(), DiffClassifier.classification(), keyword()) :: Selector.selection()
  defdelegate select(manifest, classification, opts \\ []), to: Selector
end
