# LaserBeamTia

[![CI](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml/badge.svg)](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/laser_beam_tia.svg)](https://hex.pm/packages/laser_beam_tia)
[![HexDocs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/laser_beam_tia)

**Run only the ExUnit tests affected by your git changes.**

Stop waiting on your entire test suite for a small edit. `LaserBeamTia` records what each test file actually executes inside the BEAM — functions, config keys, database tables, templates, and files — so you only run the tests your diff can actually break. Whenever something global changes (`mix.exs`, `mix.lock`, test macros, or CI config), it automatically falls back to the full suite.

- **Zero runtime dependencies** (dev/test only; never shipped in releases)
- **Deterministic, not ML guessing** (pure Elixir 1.18+ / OTP 27+)
- **Works out of the box** with Phoenix, LiveView, Ash, Ecto, Oban, Mox, Mimic, and umbrella apps

▶ **[Watch the 80-second explainer video](https://youtu.be/hBRQpuiBkfM)**

---

## Quick Start (2 Minutes)

Add `laser_beam_tia` to `deps` in `mix.exs`:

```elixir
def deps do
  [
    {:laser_beam_tia, "~> 0.3", only: [:dev, :test]}
  ]
end
```

Initialize it:

```console
mix laser_beam_tia.init              # adds .laser_beam_tia/ to .gitignore
mix laser_beam_tia.init --ci github  # also generates a self-updating GitHub Actions workflow
```

Run only the tests affected by your changes:

```console
mix test.tia --update   # builds the initial index on first run; after that, runs only impacted
                        # tests and updates the index in place
mix test.tia            # fast selective run using the current index
mix test.tia --dry-run  # preview which tests would run and why (plus any untested changed functions)
```

---

## Why Not Just `mix test --stale`?

`mix test --stale` only sees static compile-time references between modules. In real Phoenix, LiveView, Ash, and Oban apps, a lot of execution is dynamic — and editing one helper function in a shared module shouldn't re-run half your suite.

| Tool | Dynamic Dispatch (Phoenix / Ash / Oban) | Function-Level Precision | Config Keys | SQL Tables & Migrations | Runtime File Reads | Deterministic? |
|---|---|---|---|---|---|---|
| **`mix test --stale`** | Static refs only | Module-level | ❌ | ❌ | `@external_resource` only | Yes |
| **`pytest-testmon`** (Python) | Yes (15–40% overhead) | Line-level | ❌ | ❌ | ❌ | Yes |
| **ML test selectors** (Launchable, etc.) | Probabilistic | Probabilistic | Probabilistic | Probabilistic | Probabilistic | **No** |
| **`LaserBeamTia`** | **✅ (<1.5% overhead)** | **✅ Exact `{M, f, a}`** | **✅ Compile & runtime** | **✅ Ecto, Postgrex & migrations** | **✅ Templates & `File.*`** | **Yes (fail-closed)** |

---

## Real-World Results

Dogfooded on two production Elixir 1.19 / OTP 28 (Ash + Phoenix + Ecto) repos:

- **Grimoire** (`368` test files / `3,959` tests): **71.3% avg test files skipped** across 8 consecutive PRs (up to **99.7%** on focused PRs), cutting live PR-to-merge CI from **54 runner-min → 2.4 runner-min (-95.5%)** with **0 missed failures**.
- **Trellys Engine** (`2,310` test files / `29,906` tests, `4,807` BEAM modules): **76.2% avg / 92.6% median skipped** across 14 consecutive PRs (up to **99.5%** — running 12–28 files in ~30s instead of 47 CPU-minutes).
- **Recording overhead:** **+1.4%** ExUnit runtime (`+0.2s` across 1,452 tests) and **~4.5 ms** to read counters across 872 modules.

<details>
<summary>See PR-by-PR benchmark breakdown (module-level vs function-level)</summary>

Head-to-head **v2 (module-level)** vs **v3 (function-level MFA)** on 8 consecutive merged Grimoire PRs (`0` missed failures):

| PR | Change | v2 (Module) | v3 (Function MFA) | MFA Gain |
|---|---|---|---|---|
| `#321` | CLI script + new test | `1/368` (`99.7%` skip) | **`1/368` (`99.7%` skip)** | — |
| `#319` | `Walk.Trigger` confidence spectrum | `59/368` (`84.0%` skip) | **`5/368` (`98.6%` skip)** | **`-54` test files (+14.7%)** |
| `#313` | System 1 fallback chain | `6/368` (`98.4%` skip) | **`6/368` (`98.4%` skip)** | — |
| `#314` | `report_broken_check` Findings | `204/368` (`44.6%` skip) | **`108/368` (`70.7%` skip)** | **`-96` test files (+26.1%)** |
| `#320` | `Walk.Brief` lean briefs | `111/368` (`69.8%` skip) | **`111/368` (`69.8%` skip)** | Flagged **2 untested fns** |
| `#322` | `SpecialistCouncil` validation | `123/368` (`66.6%` skip) | **`119/368` (`67.7%` skip)** | **`-4` test files (+1.1%)** |
| `#317` | 45-file `DecisionModel` refactor | `126/368` (`65.8%` skip) | **`126/368` (`65.8%` skip)** | — |
| `#318` | 22-file Oban check-run migration | `368/368` (`0.0%` skip) | `368/368` (`0.0%` skip) | Intentional full fallback |

</details>

---

## How It Works

When recording an index, `LaserBeamTia` captures **seven signals directly inside the Erlang VM** and pairs them with fail-closed AST diffing when selecting tests:

1. **Functions executed (`{Module, fun, arity}`)** — OTP 27+ JIT `:code.set_coverage_mode(:function_counters)` paired with AST function diffing (`LaserBeamTia.FunctionDiff`). Editing one `def`/`defp` body runs only tests that reached that function; editing headers, macros, structs, doctests, or adding/removing functions fails closed to the whole module.
2. **Compile-time dependencies** — reads Mix's `compile.elixir` manifest (single-app or umbrella) to expand changed macros, structs, behaviours, `@derive` impls, and Ash/Phoenix DSL changes transitively.
3. **Config keys (compile-time & runtime)** — captures `Application.compile_env` and runtime `Application` lookups via isolated OTP 27+ `:trace` sessions, paired with AST diffing of `config/*.exs` (pure comments and prod/dev-only blocks don't trigger fallbacks; opaque or unmapped keys fail closed).
4. **Database tables & migrations** — auto-discovered Ecto Telemetry + `Postgrex` SQL table extraction paired with AST parsing of `priv/*/migrations/*.exs` and `priv/*/tenant_migrations/*.exs` (including static `~S` blocks, `@constants`, views, and single-file helpers).
5. **Templates & files** — tracks `@external_resource` (`.heex`, fixtures, `.md`) and runtime `File.*` / `:file.*` / `Code.*` reads across spawned processes (`:set_on_spawn`).
6. **New & unindexed tests** — any `*_test.exs` file added in your diff or present on disk that isn't in the index yet runs automatically.
7. **Fail-closed safety** — edits to `mix.exs`, `mix.lock`, `test_helper.exs`, test support macros, native code, or CI workflows automatically run the full suite (with optional `--ignore-fallback-paths` for unrelated workflow/data files).

---

## Mix Tasks & Configuration

### Local runner (`mix test.tia`)

```console
mix test.tia --update          # Run impacted tests and patch .laser_beam_tia/manifest.json
mix test.tia --record          # Force a full clean per-file baseline rebuild
mix test.tia                   # Run impacted tests for uncommitted local changes
mix test.tia --ci              # Run impacted tests for origin/HEAD...HEAD
mix test.tia --dry-run         # Print selected files, hit signals, and uncovered functions
```

Optional defaults in `config/test.exs`:

```elixir
config :laser_beam_tia,
  base: "origin/main",
  auto_update: true,
  always_run: ["test/architecture_test.exs"],
  fallback_paths: ["priv/static/"],
  ignore_fallback_paths: [".github/workflows/docs.yml"]
```

### CI building blocks (`record`, `merge`, `select`)

For **GitHub Actions**, `mix laser_beam_tia.init --ci github` generates a complete workflow (selective PR runs, incremental post-merge `--patch` updates, optional scheduled rebuild, and auto-detected Postgres).

For custom CI pipelines (GitLab, Buildkite, CircleCI, etc. — always use `fetch-depth: 0` so `git diff` has full history):

```console
# 1. Record per-file manifest (supports .json or transparent .json.gz, --partitions N, --files-from)
mix laser_beam_tia.record --per-file --out .laser_beam_tia/manifest.json.gz -- test/

# 2. Merge shards OR incrementally patch after a merge
mix laser_beam_tia.merge --out .laser_beam_tia/manifest.json.gz .laser_beam_tia/*.json
mix laser_beam_tia.merge --patch --base .laser_beam_tia/manifest.json.gz --prune-missing \
  --out .laser_beam_tia/manifest.json.gz .laser_beam_tia/delta.json

# 3. Select impacted files (prints newline-separated paths or `ALL` on fallback, plus Step Summary)
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json.gz --base origin/main \
  --format files --fail-closed --summary-out "$GITHUB_STEP_SUMMARY"
```

For opt-in recording inside an existing `mix test` invocation, you can also add `LaserBeamTia.ExUnit.maybe_record()` to `test/test_helper.exs` (a no-op unless `LASER_BEAM_TIA_OUT` and `LASER_BEAM_TIA_UNIT` are set).

---

## Ecosystem Compatibility & Limitations

Works automatically with **Elixir/OTP**, **Phoenix & LiveView** (`.heex` included), **Ash & AshPostgres** (including tenant migrations), **Ecto & Postgrex**, **Oban & Oban Pro**, **Mox**, **Mimic**, and **umbrella apps**.

**Candid boundaries:**
- **Frontend assets (`.js`, `.ts`, `.css`):** Not executed by the BEAM. If you run browser tests (Wallaby/Playwright), add `fallback_paths: ["assets/"]`.
- **NIFs (`c_src/`, `native/`) & Erlang (`.erl`/`.hrl`):** Automatically fail closed to `ALL`.
- **Sequential recording:** Per-file recording runs files sequentially inside each shard because JIT counters are VM-global; PR test runs stay fully `async: true`.
- **Non-BEAM side effects:** Couplings mediated purely through raw OS env vars or external services without shared Elixir modules aren't traced — keep repo-wide invariant tests in `always_run` and keep a periodic full rebuild on your default branch.
- **Requirements:** Elixir `1.18+` and OTP `27+`.

## License

MIT — Copyright (c) 2026 Trellys LLC.
