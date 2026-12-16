# LaserBeamTia

[![CI](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml/badge.svg)](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/laser_beam_tia.svg)](https://hex.pm/packages/laser_beam_tia)
[![HexDocs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/laser_beam_tia)

**BEAM-native Test Impact Analysis (TIA) for ExUnit** — zero Hex dependencies, pure Elixir 1.18+ / OTP 27+.

▶ **[Watch the 80-second explainer video](https://youtu.be/hBRQpuiBkfM)**

`LaserBeamTia` combines **seven real BEAM signals** captured directly inside the Erlang VM (no ML guessing) with fail-closed AST diffing so your test runs execute only the tests that can actually be affected by a change:

1. **Exact functions & modules executed (`{Module, fun, arity}`)** — OTP 27+ native JIT `:code.set_coverage_mode(:function_counters)` (~4 ms to read 800+ modules, `<1.4%` ExUnit runtime overhead) paired with fail-closed Elixir AST function diffing (`LaserBeamTia.FunctionDiff`). Editing one `def`/`defp` body inside a hub module selects only tests that reached that function, while failing closed to the whole module on headers, macros, structs, `@compile :inline`, `iex>` doctests, lexical reordering, or new functions.
2. **Compile-time, export, sibling (`@derive`), and compile-connected dependencies** — reads Elixir's `compile.elixir` manifests (single-app or umbrella) to expand changed macros, structs, behaviours, protocols, `@derive` impls, Ash/Phoenix DSL extensions, and compile-time helper chains transitively.
3. **Compile-time config keys (`Application.compile_env`)** — captured per module from `compile.elixir`, even when a test never calls `Application.get_env` at runtime.
4. **Runtime config keys (`Application` / `:application` env lookups)** — captured via isolated OTP 27+ `:trace` sessions (`:trace.session_create/3`) with C-level match specs and paired with AST diffing of `config/*.exs` (pure comments emit zero fallbacks; untouched `import_config` lines are ignored; opaque conditionals or unmapped boot-time keys fail closed).
5. **Database tables queried** — auto-discovered Ecto Telemetry SQL extraction plus zero-copy `Postgrex.{query,query!}` tracing (including AshPostgres UUID/hyphenated tenant schemas), paired with AST extraction of `priv/*/migrations/*.exs` and `priv/*/tenant_migrations/*.exs`.
6. **Compile-time `@external_resource` files** — `.heex` templates, `.tsv`, `.json`, and `.md` files embedded at compile time.
7. **Runtime files & scripts** — `File.*`, `:file.*`, and `Code.{require_file,eval_file,compile_file}` across all spawned processes (`:set_on_spawn`).

---

## Drop-In Setup (2 Minutes)

Add `laser_beam_tia` to your `deps` in `mix.exs` (zero runtime dependencies; never shipped in releases):

```elixir
def deps do
  [
    {:laser_beam_tia, "~> 0.3", only: [:dev, :test]}
  ]
end
```

Run the one-command initializer:

```console
mix laser_beam_tia.init              # adds .laser_beam_tia/ to .gitignore
mix laser_beam_tia.init --ci github  # also generates a self-updating GitHub Actions workflow
                                     # (--rebuild-schedule weekly | nightly | off)
```

Then just use `mix test.tia` locally:

```console
mix test.tia --update          # records initial index on first run; after that, runs only impacted
                               # tests and incrementally patches their entries in place!
mix test.tia                   # read-only selective run against current index
mix test.tia --dry-run         # print selected test files, hit signals, and any uncovered functions
```

For opt-in unit recording inside an existing `mix test` invocation, optionally add one line at the bottom of `test/test_helper.exs` (complete no-op unless `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` are set; strictly non-fatal on errors):

```elixir
LaserBeamTia.ExUnit.maybe_record()
```

---

## Real-World Benchmarks (Dogfooded on Two Production Ash + Phoenix + Ecto Repos)

Measured on two production Elixir 1.19 / OTP 28 repositories — **Grimoire** (`368` test files / `3,959` tests, `181,267` recorded MFA call edges) and **Trellys Engine** (`4,807` BEAM modules, `2,310` test files / `29,906` tests, `915,141` recorded MFA call edges):

| Metric | Measured Result |
|---|---|
| JIT counter read across 872 loaded modules | **~4.5 ms** |
| ExUnit runtime overhead (`120` files / `1,452` tests on `4,807`-module app) | **+0.2 s (+1.4%)** |
| Manifest merge (`8` shards → `2,310` per-file MFA entries / `915k` edges) | **2.7 s** |
| Live single-machine PR → merge vs 6-shard baseline (Grimoire) | **54 runner-min → 2.4 runner-min (-95.5%)** (`61s` PR / `62s` merge queue) |
| **App 1 (Grimoire, 368 files / 3,959 tests):** 8 consecutive merged PRs (`0` missed failures) | **71.3% avg skip** (`65.8% – 99.7%` on selective PRs) |
| **App 2 (Trellys Engine, 2,310 files / 29,906 tests):** 14 consecutive merged PRs (replay) | **76.2% avg skip** · **92.6% median skip** · up to **99.5% skip** (`12–28` files in `26–43s` CPU vs `46.9m` full CPU) |
| **Combined across both apps (22 consecutive merged PRs, incl. full-fallback migrations)** | **~74.4% avg test files skipped** |

Head-to-head **v2 (module-level)** vs **v3 (function-level MFA)** on 8 consecutive merged Grimoire PRs (`0` missed failures):

| PR | Change | v2 (Module) | v3 (Function MFA) | MFA Gain |
|---|---|---|---|---|
| `#321` | CLI script + new test | `1/368` (`99.7%` skip) | **`1/368` (`99.7%` skip)** | — |
| `#319` | `Walk.Trigger` confidence spectrum | `59/368` (`84.0%` skip) | **`5/368` (`98.6%` skip)** | **`-54` test files (+14.7%)** |
| `#313` | System 1 fallback chain | `6/368` (`98.4%` skip) | **`6/368` (`98.4%` skip)** | — |
| `#314` | `report_broken_check` Findings | `204/368` (`44.6%` skip) | **`108/368` (`70.7%` skip)** | **`-96` test files (+26.1%)** |
| `#320` | `Walk.Brief` lean briefs | `111/368` (`69.8%` skip) | **`111/368` (`69.8%` skip)** | Caught **2 untested fns** |
| `#322` | `SpecialistCouncil` validation | `123/368` (`66.6%` skip) | **`119/368` (`67.7%` skip)** | **`-4` test files (+1.1%)** |
| `#317` | 45-file `DecisionModel` refactor | `126/368` (`65.8%` skip) | **`126/368` (`65.8%` skip)** | — |
| `#318` | 22-file Oban check-run migration | `368/368` (`0.0%` skip) | `368/368` (`0.0%` skip) | Legitimate full fallback |

---

## How Does It Compare to `mix test --stale` and Other TIA Tools?

`mix test --stale` is great for local static dependency tracking (it already tracks `compile_references`, `export_references`, `runtime_references`, and `@external_resource` via `compile.elixir`). `LaserBeamTia` goes further by recording what each test *actually* executes inside the BEAM:

| Tool | Mechanism | Function-Level MFA & Dynamic Dispatch (Ash/Phoenix) | Config Keys | SQL Tables & Migrations | Runtime `File.*` | Deterministic? |
|---|---|---|---|---|---|---|
| **`mix test --stale`** | Static `compile.elixir` xref | Module-level static refs only | ❌ | ❌ | ❌ (`@external_resource` only) | Yes |
| **`pytest-testmon`** (Python) | `coverage.py` + SQLite | 15–40% runtime overhead | ❌ | ❌ | ❌ | Yes |
| **Ekstazi** (Java) | Class bytecode deps | Class-level only | ❌ | ❌ | ❌ | Yes |
| **Meta PTS / Launchable** | ML on CI history | Probabilistic | Probabilistic | Probabilistic | Probabilistic | **No** (probabilistic) |
| **`LaserBeamTia`** | **OTP 27+ JIT + `compile.elixir` + AST + Telemetry + `:trace`** | **✅ JIT MFA + compile graph** | **✅ compile + runtime** | **✅ Ecto + Postgrex + migrations** | **✅ `@external_resource` + `File.*`** | **Yes (fail-closed defaults)** |

---

## Mix Tasks

### Zero-config runner (`mix test.tia`)

```console
mix test.tia --update          # Run impacted tests and incrementally patch .laser_beam_tia/manifest.json
mix test.tia --record          # Force a full clean per-file baseline rebuild
mix test.tia                   # Run impacted tests for local working-tree edits (fail-fast ordered)
mix test.tia --ci              # Run impacted tests for origin/HEAD...HEAD
mix test.tia --dry-run         # Print selected test files, hit signals, and any uncovered functions
```

Optional project defaults in `config/test.exs`:

```elixir
config :laser_beam_tia,
  base: "origin/main",
  auto_update: true,
  always_run: ["test/architecture_test.exs"],
  fallback_paths: ["priv/static/"]
```

### 1. Per-file recording (finest granularity, single BEAM VM)

Enables OTP 27+ `:function_counters` before `app.start`, auto-discovers Ecto repos from `:ecto_repos` (single-app or umbrella), and resets JIT counters and trace sessions synchronously between each `*_test.exs` file:

```console
mix laser_beam_tia.record --per-file --out .laser_beam_tia/manifest.json -- test/
```

Supports `--files-from <path>`, `--partitions N` (with `MIX_TEST_PARTITION`), `--failed-out <path>`, `--no-deps-check`, `--no-compile`, and standard ExUnit flags (`--exclude`, `--include`, `--only`, `--seed`, `--timeout`).

### 2. Merge or incrementally patch manifests

```console
# Full merge across shards:
mix laser_beam_tia.merge --out .laser_beam_tia/manifest.json .laser_beam_tia/*.json

# Incremental post-merge patch (replaces updated test entries + prunes deleted test files):
mix laser_beam_tia.merge --patch --base .laser_beam_tia/manifest.json --prune-missing \
  --out .laser_beam_tia/manifest.json .laser_beam_tia/delta.json
```

### 3. Select impacted tests

```console
# Markdown report for GitHub Step Summary (includes Untested-Diff X-Ray & CAUGHT/MISSED accuracy)
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --base origin/main --format markdown

# Structured JSON
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --base origin/main --format json

# Newline-separated test files ready for `mix test` (auto-routes new tests, drops deleted tests,
# and outputs `ALL` on repo-wide fallbacks or shallow-clone errors). Add `--fail-closed` in CI
# so unexpected errors emit `ALL` instead of failing selection, and `--summary-out` to write the
# Markdown summary in the same single pass.
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --base origin/main \
  --format files --fail-closed --summary-out "$GITHUB_STEP_SUMMARY"

# Monorepo subdirectory + local pre-push working-tree diff + always-run invariant tests
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json --cwd /path/to/repo \
  --subdir apps/my_app --base origin/main --working-tree \
  --always-run test/architecture_test.exs --format files
```

---

## CI Quick Start (GitHub Actions, GitLab, Buildkite, CircleCI)

For **GitHub Actions**, generate a ready-to-use, self-updating workflow in one command:

```console
mix laser_beam_tia.init --ci github --rebuild-schedule weekly
```

This creates `.github/workflows/laser_beam_tia.yml` with:
- **Pull requests:** restores `.laser_beam_tia/manifest.json` from cache, runs only impacted tests (single-pass selection + GitHub Step Summary), and fails closed to full `mix test` on missing manifests or repo-wide changes.
- **Merges to your default branch:** runs only the tests impacted since the cached manifest's recorded commit (`--base-from-manifest`), incrementally patches `.laser_beam_tia/manifest.json`, prunes deleted test files, and saves a fresh cache entry (serialized via `concurrency:` so back-to-back merges never race).
- **Optional clean rebuild:** runs on your chosen schedule (`weekly`, `nightly`, or `off`) plus manual `workflow_dispatch`.
- **Auto-detected Postgres:** if `:ecto_sql` or `:ash_postgres` is in `mix.exs`, the generated workflow automatically provisions Postgres 17 and runs `mix ecto.create` + `mix ecto.migrate`.

> **Important for custom CI pipelines (GitLab, Buildkite, CircleCI, etc.):** Always fetch full git history (e.g. `fetch-depth: 0`) so `git diff` and `git merge-base` can inspect base commit blobs. If a shallow clone is detected, `laser_beam_tia.select` fails closed to `ALL`.

---

## Ecosystem Compatibility & Known Boundaries

Because `LaserBeamTia` instruments the Erlang VM (BEAM) directly rather than relying on framework-specific plugins, it works automatically across the Elixir ecosystem:

| Stack / Feature | Coverage | Notes |
|---|---|---|
| **Elixir / OTP (`GenServer`, `Task`, `Broadway`, `Mox`, `Req`, etc.)** | **Automatic** | Tracked via OTP 27+ JIT `{Module, fun, arity}` counters across spawned processes (`:set_on_spawn`) and Mix's `compile.elixir` graph. |
| **Mimic** | **Automatic** | Copied modules are counted through Mimic's renamed original module, including `defp` functions. A test file that stubs a module records that module. In the file where a module is first copied, the module is recorded as opaque: any change to it selects that file. |
| **Oban & Oban Pro** | **Automatic** | Workers, workflows, batches, cron config (`config/*.exs`), and `oban_jobs` SQL queries are all normal BEAM functions, config lookups, and Ecto tables. |
| **Ash & Ash Extensions** (`ash_postgres`, `ash_oban`, `ash_graphql`, `ash_json_api`, `ash_authentication`, etc.) | **Automatic** | Function body edits are MFA-narrow; Ash DSL header edits (`attributes`, `actions`, `relationships`) safely fail closed to the resource and its `compile_dependents`. Tenant migrations (`priv/*/tenant_migrations`) are parsed automatically. |
| **Phoenix, LiveView, HEEx, Plug, Channels, Absinthe** | **Automatic** | Modules and functions are tracked via JIT counters; `.heex` templates via `@external_resource`. |
| **Ecto & Postgres (`Postgrex`)** | **Automatic** | Ecto Telemetry + `Postgrex` SQL tracing + migrations + `structure.sql` fallback. Ecto on SQLite/MySQL is also tracked via Ecto Telemetry (raw non-Ecto driver calls are currently hooked for `Postgrex`). |
| **Umbrella Apps** | **Automatic** | Auto-discovers umbrella `apps/*/compile.elixir`, Ecto repos, migrations, and native paths. |
| **Frontend Assets (`.js`, `.ts`, `.css`, Tailwind)** | **Config opt-in** | Non-BEAM files aren't executed by the VM. If you run browser tests (Wallaby/Playwright), add `fallback_paths: ["assets/"]` in `config/test.exs`. |
| **NIFs (`c_src/`, `native/` Rustler/Zigler) & Erlang (`.erl`/`.hrl`)** | **Fail-closed (`ALL`)** | Safe by default — edits to native code or `mix.exs`/`mix.lock` trigger a full test run. |
| **CI Providers** | **Any CI** | Zero CI lock-in (pure Mix tasks). `mix laser_beam_tia.init --ci github` generates a ready-made GitHub Actions workflow; GitLab, Buildkite, and CircleCI templates are welcome contributions! |

---

## Limitations & Tradeoffs (Read Before Adopting)

We believe TIA tools should be candid about their exact boundaries:

1. **Fail-closed module boundaries:** `LaserBeamTia.FunctionDiff` narrows edits strictly to `{Module, fun, arity}` when only existing `def`/`defp` bodies (or non-doctest `@doc`/`@spec`/`@impl`) change. Edits to module headers (`use`, `@attr`, `defstruct`, `defmacro`, Ash/Ecto DSL blocks), `@compile :inline`, `iex>` doctests, lexical reordering, or added/removed functions intentionally fail closed to the whole module and its transitive `compile_dependents`.
2. **Sequential per-file recording:** Because OTP 27+ JIT coverage counters are VM-global, `--per-file` executes test files sequentially inside each shard (paying VM boot & DB seeding once per shard). After the initial index is recorded, merges only re-record impacted tests via incremental patching (`mix laser_beam_tia.merge --patch`), while PRs execute selected files with full `async: true` parallelism.
3. **Indirect runtime couplings:** Couplings mediated purely through opaque external side effects (remote HTTP services, OS env vars mutated outside `config/*.exs`, or raw `:ets`/`:persistent_term` writes without calling a shared app module) are outside BEAM signal tracing. Keep critical repo-wide invariant tests in `always_run` and keep an optional periodic clean rebuild (weekly or nightly) on your default branch.
4. **Modules reloaded during a test file:** When a module loses its counters during a test file (deleted, reloaded, or replaced by `:meck` or a similar library), `LaserBeamTia` cannot see which of its functions ran. It records the module in `opaque_modules`, so any change to that module selects the file. Counters are attached again before the next file, unless the loaded code differs from the module's `.beam` file (an active mock), which is never reloaded.
5. **Elixir 1.18+ / OTP 27+ required:** Uses OTP 27's built-in `:json` module, isolated `:trace` sessions, and native JIT `:code.set_coverage_mode(:function_counters)`.

## License

MIT — Copyright (c) 2026 Trellys LLC.
