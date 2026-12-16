# LaserBeamTia

[![CI](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml/badge.svg)](https://github.com/Trellys-LLC/laser_beam_tia/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/laser_beam_tia.svg)](https://hex.pm/packages/laser_beam_tia)
[![HexDocs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/laser_beam_tia)

**Run only the ExUnit tests that your git changes can actually break.**

If you change 10 lines in a big Elixir app, you shouldn't have to sit through 2,000 unrelated tests. `LaserBeamTia` watches your tests run once, learns what each test file actually touches (functions, config, database tables, templates, and files), and from then on only runs the tests affected by your diff.

Whenever it isn't 100% sure — like when you edit `mix.exs`, `mix.lock`, test macros, or CI config — it plays it safe and runs the full suite.

- **Zero runtime dependencies** (dev/test only; never ships to production)
- **No AI or guesswork** — it tracks what actually ran inside Elixir
- **Works out of the box** with Phoenix, LiveView, Ash, Ecto, Oban, Mox, Mimic, and umbrella apps

▶ **[Watch the 80-second walkthrough](https://youtu.be/hBRQpuiBkfM)**

---

## Try It in 2 Minutes

**1. Add it to `deps` in `mix.exs`:**

```elixir
def deps do
  [
    {:laser_beam_tia, "~> 0.3", only: [:dev, :test]}
  ]
end
```

**2. Run the setup task:**

```console
mix laser_beam_tia.init              # adds .laser_beam_tia/ to .gitignore
mix laser_beam_tia.init --ci github  # also generates a ready-to-use GitHub Actions workflow
```

**3. Use `mix test.tia` instead of `mix test`:**

```console
mix test.tia --update   # first run builds the map; every run after that only runs affected tests
                        # and keeps the map up to date
mix test.tia            # fast run using the current map
mix test.tia --dry-run  # preview which tests would run and why (no tests executed)
```

---

## Why Not Just `mix test --stale`?

`mix test --stale` is great, and it's built right into Mix — it just only sees **compile-time links** between modules. In a real Phoenix, LiveView, Ash, or Oban app, a lot of code runs dynamically, and a single shared module can pull in half your suite.

`LaserBeamTia` goes further by watching what each test **actually runs**:

- **Function-level, not just whole modules:** edit one function in a big helper module, and only the tests that called *that* function run.
- **Catches dynamic code:** LiveView routes, Ash actions, Oban workers, and Mimic mocks are all tracked automatically.
- **Tracks config, database tables, and files:** edit one key in `config/test.exs`, add a migration, or change a `.heex` template or fixture file, and only the tests touching that key, table, or file run.
- **Safe by default:** if an edit changes a macro, struct, dependency, or anything risky, it runs the full suite instead of guessing.

---

## How It Works (The Simple Version)

1. **Map your suite once:** `LaserBeamTia` runs your test files and records a lightweight map (`.laser_beam_tia/manifest.json`) of every function, config key, database table, and file each test touched.
2. **Match your git diff:** When you change code, it reads your git diff, checks what actually changed, and picks only the tests in the map that could be affected — plus any brand-new test files added since the last map.
3. **Keep the map fresh:** After a merge (or when you pass `--update` locally), it re-records only the changed tests and patches the map in place.

<details>
<summary>Under the hood (for the curious)</summary>

`LaserBeamTia` uses built-in Elixir 1.18+ / OTP 27+ primitives with zero external dependencies:

- **Function counters:** OTP 27+ native `:code.set_coverage_mode(:function_counters)` (~4.5 ms to read 800+ modules, ~1.4% ExUnit overhead) paired with `LaserBeamTia.FunctionDiff` to narrow pure `def`/`defp` body edits to exact `{Module, fun, arity}` entries.
- **Compile-time graph:** reads Mix's `compile.elixir` manifests (single-app or umbrella) to transitively expand changed macros, structs, behaviours, `@derive` impls, `@external_resource` files, and `Application.compile_env` keys.
- **Runtime tracing:** isolated OTP 27+ `:trace` sessions track `Application` config lookups, `File.*`/`:file.*`/`Code.*` reads across spawned processes (`:set_on_spawn`), `Postgrex` SQL queries, and `Mimic` stubs/reloads.
- **SQL & config parsing:** Ecto Telemetry + SQL table extraction paired with migration parsing (`priv/*/migrations` and AshPostgres `priv/*/tenant_migrations`) and `config/*.exs` diffing (ignoring comments and prod/dev-only blocks while falling back on opaque or unmapped keys).

</details>

---

## Real-World Numbers

We run `LaserBeamTia` every day on two production Elixir 1.19 / OTP 28 apps (Phoenix + Ash + Ecto):

- **Grimoire** (`368` test files / `3,959` tests): **71.3% avg test files skipped** across 8 consecutive PRs (up to **99.7%** on focused PRs), cutting CI from **54 runner-minutes to 2.4 runner-minutes (-95.5%)** with **0 missed failures**.
- **Trellys Engine** (`2,310` test files / `29,906` tests): **76.2% avg / 92.6% median skipped** across 14 consecutive PRs (up to **99.5%** — running 12–28 files in ~30 seconds instead of 47 CPU-minutes).
- **Recording overhead:** about **+1.4%** runtime (`+0.2s` across 1,452 tests).

<details>
<summary>See the PR-by-PR breakdown on Grimoire</summary>

| PR | Change | Module-level (v2) | Function-level (v3) |
|---|---|---|---|
| `#321` | CLI script + new test | `1/368` (`99.7%` skip) | **`1/368` (`99.7%` skip)** |
| `#319` | Confidence spectrum edit | `59/368` (`84.0%` skip) | **`5/368` (`98.6%` skip)** |
| `#313` | Fallback chain fix | `6/368` (`98.4%` skip) | **`6/368` (`98.4%` skip)** |
| `#314` | Broken-check reporting | `204/368` (`44.6%` skip) | **`108/368` (`70.7%` skip)** |
| `#320` | Lean briefs | `111/368` (`69.8%` skip) | **`111/368` (`69.8%` skip)** |
| `#322` | Council validation | `123/368` (`66.6%` skip) | **`119/368` (`67.7%` skip)** |
| `#317` | 45-file refactor | `126/368` (`65.8%` skip) | **`126/368` (`65.8%` skip)** |
| `#318` | Database migration | `368/368` (`0.0%` skip) | `368/368` (`0.0%` skip — full safety run) |

</details>

---

## Configuration & CI

### Optional settings (`config/test.exs`)

```elixir
config :laser_beam_tia,
  base: "origin/main",
  auto_update: true,
  always_run: ["test/architecture_test.exs"],         # tests you always want to run
  fallback_paths: ["assets/"],                        # paths that should trigger a full suite run
  ignore_fallback_paths: [".github/workflows/docs.yml"] # safe paths that shouldn't force a full run
```

### GitHub Actions (one command)

```console
mix laser_beam_tia.init --ci github --rebuild-schedule weekly
```

This creates `.github/workflows/laser_beam_tia.yml` that runs only impacted tests on pull requests, patches the map automatically after merges to `main`, provisions Postgres if your app uses Ecto/AshPostgres, and rebuilds the full map on your chosen schedule (`weekly`, `nightly`, or `off`).

### Custom CI (GitLab, Buildkite, CircleCI, etc.)

Make sure your CI checks out full git history (`fetch-depth: 0`) so `git diff` can inspect the base commit:

```console
# 1. Record a per-file map (.json or transparent .json.gz, supports --partitions N)
mix laser_beam_tia.record --per-file --out .laser_beam_tia/manifest.json.gz -- test/

# 2. Merge shards or patch after a merge
mix laser_beam_tia.merge --out .laser_beam_tia/manifest.json.gz .laser_beam_tia/*.json
mix laser_beam_tia.merge --patch --base .laser_beam_tia/manifest.json.gz --prune-missing \
  --out .laser_beam_tia/manifest.json.gz .laser_beam_tia/delta.json

# 3. Pick tests to run (prints file paths or `ALL` when a full run is needed)
mix laser_beam_tia.select --manifest .laser_beam_tia/manifest.json.gz --base origin/main \
  --format files --fail-closed --summary-out "$GITHUB_STEP_SUMMARY"
```

---

## Good to Know Before Adopting

- **Requirements:** Elixir `1.18+` and OTP `27+`.
- **Frontend assets (`.js`, `.ts`, `.css`):** Not executed inside Elixir. If you run browser tests (Wallaby/Playwright), add `fallback_paths: ["assets/"]` in `config/test.exs`.
- **Native code (`c_src/`, `native/`, `.erl`):** Automatically triggers a full test run.
- **Recording speed:** Building the map runs test files one at a time inside each shard so coverage stays isolated per file; normal PR runs stay fully parallel (`async: true`).
- **Outside side effects:** Tests coupled only through raw OS environment variables or external services (without sharing Elixir code) aren't tracked — put repo-wide invariant tests in `always_run` and keep a periodic full rebuild (weekly or nightly) on `main`.

## License

MIT — Copyright (c) 2026 Trellys LLC.
