# Changelog

All notable changes to `laser_beam_tia` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.11] - 2026-12-16

### Fixed
- **Elixir 1.20 / OTP 29 compatibility**: Resolved all compiler and Dialyzer warnings on Elixir 1.20.4 / OTP 29.1.1 — renamed `LaserBeamTia.Recorder.record()` to `recording()` to avoid clashing with OTP 29's new built-in `record()` type, pinned bitstring sizes in git diff parsing, removed unreachable/redundant branches in `CompilerGraph` and `MigrationDiff` (also allowing paren-less 0-arity `defp` migration helpers to resolve), and added Elixir 1.20.4 / OTP 29.1.1 to the CI matrix.

### Changed
- **Clearer README & HexDocs**: Rewrote the README and Hex package description in plain language with a 2-minute quickstart and collapsible VM internals.

## [0.3.10] - 2026-12-16

### Fixed
- **Fail closed on macro/`using` edits in `test/support/*.ex`**: Because `*_test.exs` files are compiled at runtime by ExUnit rather than by Mix's `compile.elixir` manifest, editing a `defmacro`, `defmacrop`, or `ExUnit.CaseTemplate` `using` block inside `test/**/*.ex` now triggers a safe full-suite fallback — while pure runtime `def`/`defp` body edits in those helpers (and non-macro helpers like fixture/mock modules) remain selective.

## [0.3.9] - 2026-12-16

### Fixed
- **Auto-run unindexed test files on disk**: `LaserBeamTia.Selector.select/3` now automatically includes any `*_test.exs` file present under `cwd` (`test/` or umbrella `apps/*/test/`) that is not yet recorded in the baseline manifest (for example, a test file merged to `main` after a nightly baseline was built), closing the stale-baseline blind spot without needing a full fallback.
- **Ignore non-`:test` `config_env()` blocks in `config/runtime.exs`**: `ConfigDiff` now skips provably non-`:test` guards without an `else` clause (`if config_env() == :prod`, `if config_env() == :dev`, `if config_env() != :test`, `if config_env() in [:dev, :prod]`, `unless config_env() == :test`), avoiding false full-suite fallbacks on production-only runtime config edits while still failing closed on `:test`, `else`, or dynamic guards.

## [0.3.8] - 2026-12-16

### Fixed
- **Missed tests with Mimic and other module-reloading mocks**: Mimic copies a module lazily on its first stub, after coverage mode is back to `:none`, so the copy had no counters. From that test file on, no file recorded the module, and changes to it selected no tests. The recorder now:
  - Counts copied modules through Mimic's renamed original module (`<Mod>.Mimic.Original.Module`), including `defp` functions, by rebuilding that module with counters before the next test file.
  - Records a module that a test stubs through `Mimic.stub/1,3`, `expect/3,4`, `reject/1,3`, or `stub_with/2`, even when its real code never runs.
  - Records a module that loses its counters during a test file (deleted, reloaded, or replaced) in a new unit field `opaque_modules`. The selector treats any change to an opaque module as a hit, and the Untested-Diff X-Ray no longer reports its functions as uncovered.
  - Attaches counters again before the next test file to deleted or autoloaded modules, and never reloads a module whose loaded code differs from its `.beam` file (an active mock).
- **Single-tag `:exclude` from a test helper**: `mix laser_beam_tia.record --per-file` (also used by `mix test.tia --record` and `--update`) kept `ExUnit.start(exclude: :slow)` from `test/test_helper.exs` as a bare atom, while `mix test` turns it into a list. Code that reads `ExUnit.configuration()[:exclude]` as a list (for example `tag in exclude` in a `setup_all`) raised, so those files recorded no tests, and passing `--exclude` crashed with `ArgumentError`. `PerFile` now always leaves a list in `:exclude`, as `mix test` does.

## [0.3.7] - 2026-12-16

### Added
- **`--ignore-fallback-paths` / `:ignore_fallback_paths`**: Optional exact paths or directory prefixes (on `DiffClassifier.classify/2`, `mix laser_beam_tia.select`, `mix test.tia`, and `config :laser_beam_tia`) that opt non-harness data files (e.g. `test/support/credo_baseline.exs`) or unrelated workflow files out of forcing full-suite fallbacks, while keeping them in `classification.files` so runtime `files_read` matching still selects dependent tests.
- **SQL view DDL extraction**: `LaserBeamTia.Recorder.extract_tables/1` (and migration SQL parsing) now extracts `CREATE [OR REPLACE] [MATERIALIZED] VIEW` and `DROP [MATERIALIZED] VIEW` names and ignores `LATERAL` / `pg_timezone_names`.

### Fixed
- **Static SQL & helper resolution in Ecto migrations (`MigrationDiff`)**: Resolves literal `~S`/`~s` sigil strings, single-assignment module `@constants`, static string concatenation/interpolation, and single-file private helpers (e.g. `drop_invalid_index(@idx)` and `LATERAL` join helpers) without forcing a full-suite fallback — while still failing closed on runtime arguments, reassigned `@attrs`, `repo().query!`, or unbounded recursion.

## [0.3.6] - 2026-12-15

### Added
- **Transparent gzip compression for manifests (`manifest.json.gz`)**: `LaserBeamTia.Manifest.write!/2` automatically compresses with OTP's built-in `:zlib.gzip/1` when the output path ends in `.gz` (shrinking a 2,310-file / 915k-edge manifest from **53 MB → 6.5 MB, 8.2× smaller** with zero dependencies), and `Manifest.read/1` transparently detects and decompresses gzipped files.

## [0.3.5] - 2026-12-15

### Fixed
- **Eliminated Ash `Change`/`Action` cross-domain compile-cycle over-expansion**: Removed automatic 1-hop runtime-ref folding from `CompilerGraph` (`Resource --compile--> AshChange --runtime--> OtherDomain` only validates the behaviour at compile time and invokes `OtherDomain` at runtime). On a 4,807-module Ash + Phoenix app, this dropped a single-domain PR from `1,785/2,310` (`22.7%` skip, `1,552` expanded modules) down to **`637/2,310` (`72.4%` skip, `12` expanded modules)** and shrank `compile_dependents` to **`482 KB` (73× smaller than `v0.3.2`)**.

## [0.3.4] - 2026-12-15

### Fixed
- **Phoenix / Ash / Mox precision breakthrough (jumped real-world 2,310-file repo skip rates from ~20% → 76–99.5%)**:
  - Added `{:behaviour_info, 1}` and `{:__mock_for__, 0}` to ignored compiler/Mox metadata functions in `LaserBeamTia.Recorder` so `Mox.stub_with/2` in `DataCase`/`ConnCase` setup no longer marks unrelated behaviours and mocks as executed on every test file.
  - Stopped multi-module `test/support/*.ex` files (such as `test/support/mocks.ex` defining dozens of `Mox.defmock` modules) from cross-contaminating `compile_dependents` across unrelated domains.
  - Bounded macro compile-connected helper expansion to 1-hop `lib/` `compile_refs` (skipping large runtime hubs like Phoenix `Router`/`Endpoint`/`Application`), preventing edits to a single LiveView from expanding transitively across the entire app while shrinking `compile_dependents` on a 4,807-module repo from **35.4 MB → ~707 KB (50× smaller)**.

## [0.3.3] - 2026-12-15

### Fixed
- **23×–40× smaller manifests on large Ash/Phoenix apps**: Factored compile-connected runtime chains (`Consumer --compile--> Macro --runtime*--> Helper`) out of `compile_dependents` into an optional compact `runtime_dependents` map and replaced quadratic sibling cliques with linear stars. On a 4,807-module Ash + Phoenix repo, `compile_dependents` dropped from **35.4 MB (809k edges) → ~1.1 MB** while expanding the exact same compile-connected closure on demand in `<1 ms`.
- **`mix laser_beam_tia.record` flag parsing**: Accepted `--partitions` and standard ExUnit flags (`--exclude`, `--include`, `--only`, `--seed`, `--timeout`, `--trace`, `--max-failures`, `--color`) both **before** and **after** `--`.
- **Sharper function-level selection**: Body-only function edits inside a module that appears as a `compile_dependents` / `runtime_dependents` key no longer promote the edited module itself into `transitive_mods`, preserving exact `{Mod, fun, arity}` precision on the edited module while still expanding its true compile-time consumers.

## [0.3.2] - 2026-12-15

### Added
- **Zero-toil CI & scale hardening:**
  - `mix laser_beam_tia.init --ci github` now uses unique cache save keys (`...-${{ github.sha }}-${{ github.run_id }}-${{ github.run_attempt }}`), serializes base-branch updates via `concurrency:` (no merge-to-main patch races), auto-detects `:ecto_sql` / `:ash_postgres` to include Postgres 17 + `ecto.create`/`ecto.migrate`, and diffs post-merge updates from `manifest.git_sha` (`--base-from-manifest`) so failed/skipped runs self-heal on the next merge.
  - Added `--fail-closed`, `--summary-out`, and `--base-from-manifest` to `mix laser_beam_tia.select` (also reading `config :laser_beam_tia` defaults), and `--files-from` to `mix laser_beam_tia.record` (immune to `xargs` `ARG_MAX` clobbering and spaces in filenames).
  - Auto-detects default Git base ref (`origin/HEAD` → `origin/main` → `origin/master` → `HEAD`) in `mix test.tia` and `mix laser_beam_tia.select`.
  - Added `.gitlab-ci.yml`, `.buildkite/`, `.circleci/`, umbrella `c_src/`/`native/`, and `.erl`/`.hrl` to default fail-closed fallbacks.

### Fixed
- Atomic `LaserBeamTia.Manifest.write!/2` (write temp file + rename) so killed runs never leave half-written JSON.
- Eliminated `O(N²)` `all_units -- selected` and full-manifest flattening during uncovered-function scanning in `LaserBeamTia.Selector` for 5,000+ file suites.
- `LaserBeamTia.PerFile` now prints `[i/n]` progress and isolates load/compile errors in individual test files without aborting the entire recording loop.

## [0.3.1] - 2026-12-15

### Added
- **Incremental manifest patching (`LaserBeamTia.Manifest.patch/3`, `mix laser_beam_tia.merge --patch --base ... --prune-missing`):** Replaces updated test entries in place (removing stale edges instead of unioning), refreshes `compile_dependents`, and automatically prunes deleted `*_test.exs` files — keeping indexes fresh after every merge without requiring nightly full rebuilds.
- **Self-updating local loop (`mix test.tia --update` and `config :laser_beam_tia, auto_update: true`):** Records the initial index automatically on first run if missing, then runs only impacted tests and patches their entries in place.
- **One-command drop-in setup (`mix laser_beam_tia.init`):** Updates `.gitignore` and optionally generates a self-updating `.github/workflows/laser_beam_tia.yml` (`--ci github --rebuild-schedule weekly|nightly|off`) using incremental post-merge patching plus configurable off-minute full rebuild schedules.

## [0.3.0] - 2026-12-14

### Added
- **AshPostgres & Phoenix ecosystem hardening:**
  - Supports AshPostgres `priv/*/tenant_migrations/*.exs` alongside `priv/*/migrations/*.exs`, failing closed on interpolated SQL or dynamic `table/1` calls.
  - Supports UUID/hyphenated tenant schema prefixes (`"org_550e8400-..."."users"`, `"tenant-1"."invoices"`), `CREATE POLICY ... ON`, `CREATE TRIGGER ... ON`, and iodata SQL in `LaserBeamTia.Recorder.extract_tables/1`.
  - Full umbrella project auto-discovery (`apps_paths`, `apps/*/test`, `apps/*/test/test_helper.exs`, `apps/*/config/*.exs`) across `LaserBeamTia.ExUnit.maybe_record/1`, `LaserBeamTia.PerFile`, and Mix tasks.
  - `mix test.tia --dry-run` now lists every selected test file with hit signals and supports `config :laser_beam_tia` project defaults (`:base`, `:always_run`, `:fallback_paths`).
- **Modular internal architecture & strict static analysis:**
  - Decomposed `Recorder`, `DiffClassifier`, and `Selector` into small, focused submodules (`Identifiers`, `SqlTables`, `Git`, `CLI`, `Recorder.{Counters,Tracer,EctoTelemetry}`, `DiffClassifier.{AstHelpers,ConfigDiff,MigrationDiff}`, `Selector.Reporter`).
  - Zero `mix credo --strict` issues, zero `mix dialyzer` warnings, zero `mix docs --warnings-as-errors` warnings, and organized HexDocs module groups (while keeping **zero runtime dependencies**).
  - Added `test/adversarial_soundness_test.exs` covering 10+ adversarial soundness and security scenarios.

### Fixed
- **Soundness & BEAM runtime fixes:**
  - Broadened synthetic BEAM helper regex (`~r/^-(?:inlined-)?(.+?)\/(\d+)-/`) to properly attribute Elixir `-anonymous-`, `-lists^foldl/2-`, `-mc^`, and `-lbc^` helpers.
  - Non-`String.Chars` config keys (e.g. tuple keys) now format via `inspect/1` instead of crashing the collector, and the collector uses `spawn_monitor` + off-heap message queue + C-level match specs (filtering ignored apps and zero-copy Postgrex SQL extraction) with static `:laser_beam_tia` trace session name.
  - Fixed dead `map_size(direct_funs) == 0` guard on `%MapSet{}` in `Selector`, operator MFA parsing (`MyApp.Math.//2`), `:call_count` `defp` blind spot (fails closed to module-level), `:code.soft_purge/1` before `:code.load_file/1`, and `:null` JSON encoding/decoding in `Manifest`.
  - `FunctionDiff` now fails closed on lexical `def` reordering across directives, `@compile :inline`, `iex>` doctest edits, `def unquote(...)`/`unquote_splicing`, and added/removed functions; `AstHelpers` handles leading `Elixir.` roots and nested `defimpl` with implicit `for:` or `for: __MODULE__`.
  - `ConfigDiff` eliminates the piggyback bypass (any edited conditional/opaque statement fails closed), tracks ordered variable rebindings, ignores pure `#` comment edits, and fails closed when `base_ref: nil`.
  - `CompilerGraph` captures compile-connected chains (`Consumer --compile--> Macro --runtime--> Helper`), co-defined sibling modules (`@derive`), and `Application.compile_env(app, [])`, with schema validation logging on `compile.elixir`.
  - `Selector` fails closed on empty manifests, prevents `app:*` from suppressing unmapped boot-time config fallbacks, and strengthens `disjoint?/2` against uncovered-function + new-test collisions.
- **Git & CLI security fixes:**
  - Three-dot diffs now read before-blobs from `git merge-base`, separate stderr from `-z` stdout streams, validate refs against option injection (`--base=--quiet` / `--output=...`), use NUL-delimited `git cat-file --batch -Z` with receive timeouts, canonicalize symlinked `cwd` paths (e.g. macOS `/tmp`), validate `Manifest.read/1` JSON types, reject unknown CLI flags, and handle glob metacharacters in directory paths.

## [0.2.2] - 2026-12-14

### Fixed
- **Prevent OTP 28 `asmjit` `JitAllocator` abort on 4,000+ module suites (`LaserBeamTia.Recorder`):** Immediately resets `:code.set_coverage_mode(:none)` after ensuring app modules have counters attached. Already-loaded app modules retain their native JIT function counters, while dynamically compiled `*_test.exs` and mock modules stop allocating JIT coverage blocks.

## [0.2.1] - 2026-12-14

### Fixed
- **Crash-proof `LaserBeamTia.ExUnit.maybe_record/1` and `LaserBeamTia.FailureFormatter`:** Wrapped both recorder startup and `ExUnit.after_suite` manifest writing in `rescue`/`catch` logging non-fatal warnings (`Logger.warning`) so recording errors (e.g., unwritable output paths or unexpected runtime states) can never fail a CI test partition.
- Added function count (`functions=...`) to `LaserBeamTia.ExUnit.maybe_record/1` completion log line.

## [0.2.0] - 2026-12-14

### Added
- **Function-level `{Module, fun, arity}` (MFA) JIT coverage (`Recorder`, `Manifest` v3, `FunctionDiff`, `Selector`):**
  - Retains exact `{fun, arity}` counters from OTP 27+ `:code.get_coverage(:function, mod)` (mapping compiler-generated anonymous/comprehension helpers back to their parent function) instead of collapsing to coarse module booleans.
  - Sound, fail-closed Elixir AST function differ (`LaserBeamTia.FunctionDiff`): isolates edits inside `def`/`defp` bodies (expanding default arguments across all generated arities and binding `@doc`/`@spec`/`@impl` to their target function), while failing closed to whole-module + `compile_dependents` whenever module headers (`use`, `@attr`, `@moduledoc`, `defstruct`, `defmacro`, Ash/Ecto DSL blocks) change.
  - Pure `#` comment edits emit no module/function breakers while still preserving `files` so any source-reading test still executes.
  - Full backwards compatibility with v2 module-only manifests.
- **Untested-Diff X-Ray (`uncovered_functions`):** Surfaces edited functions with 0 recorded covering tests in JSON, Markdown reports, and `mix test.tia`.
- **Fail-fast risk & duration ordering:** `PerFile` records `duration_ms` per test file; `Selector` orders `selected_test_files` by risk tier (direct tests → direct fn/module hits → transitive/config/table/file → always-run) and fastest-first within each tier.
- **Disjoint merge-queue proofs (`Selector.disjoint?/2`):** Proves when two concurrent selective PRs touch non-overlapping test closures.
- **Zero-config `mix test.tia`:** One-command local & CI runner (`mix test.tia --record`, `mix test.tia`, `mix test.tia --ci`, `mix test.tia --dry-run`).

## [0.1.0] - 2026-12-14

### Added
- **OTP 27+ native JIT function coverage (`LaserBeamTia.Recorder`)** with automatic `:call_count` fallback, isolated OTP 27+ `:trace` sessions (`:trace.session_create/3`), and race-free `:trace.delivered/2` drain barriers.
- **Single-VM per-file recording (`LaserBeamTia.PerFile` & `mix laser_beam_tia.record --per-file`)** with `--partitions`, `--failed-out`, `--no-deps-check`, `--no-compile`, ExUnit flag forwarding, and automatic Ecto Repo telemetry discovery.
- **Compile-time dependency graph (`LaserBeamTia.CompilerGraph`)** reading Elixir's `compile.elixir` manifests (single-app and umbrella) for transitive compile/export dependents, `Application.compile_env` keys, and `@external_resource` paths.
- **AST diff classification (`LaserBeamTia.DiffClassifier`)** with single-pass chunked `git cat-file --batch` (`LaserBeamTia.GitBlobs`), `defmodule`/`defprotocol`/`defimpl` extraction, epoch-aware `config/*.exs` diffing (ignoring untouched `import_config`), Ecto migration table extraction, monorepo `--subdir` scoping, and `--working-tree` local diffing.
- **Selector (`LaserBeamTia.Selector` & `mix laser_beam_tia.select`)** with transitive compile-dep expansion, unmapped boot-time config safety fallback, `--always-run` ratchet tests, new-test auto-routing, deleted-test filtering, shallow-clone safety, and `markdown` / `json` / `files` output formats.
- **ExUnit integration (`LaserBeamTia.ExUnit` & `LaserBeamTia.FailureFormatter`)** for zero-overhead opt-in recording and exact failing-file shadow accuracy verification.
