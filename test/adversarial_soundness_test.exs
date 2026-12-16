defmodule LaserBeamTia.AdversarialSoundnessTest do
  use ExUnit.Case, async: false

  alias LaserBeamTia.{
    DiffClassifier,
    FunctionDiff,
    Git,
    Identifiers,
    Manifest,
    PerFile,
    Recorder,
    Selector,
    SqlTables
  }

  alias Mix.Tasks.LaserBeamTia.{Init, Merge}
  alias Mix.Tasks.LaserBeamTia.Select, as: SelectTask

  test "SqlTables handles AshPostgres UUID/hyphenated tenant schemas, triggers, policies, and iodata" do
    uuid_sql =
      ~s(SELECT * FROM "org_550e8400-e29b-41d4-a716-446655440000"."users" JOIN "tenant-1"."invoices" ON true)

    assert SqlTables.extract(uuid_sql) == ["users", "invoices"]
    assert SqlTables.extract("CREATE POLICY rls ON public.accounts") == ["accounts"]
    assert SqlTables.extract("CREATE TRIGGER audit_tr AFTER INSERT ON orders") == ["orders"]
    assert SqlTables.extract(["SELECT * FROM ", "public.payments"]) == ["payments"]
  end

  test "DiffClassifier handles AshPostgres tenant_migrations and fails closed on interpolated SQL" do
    dir = make_tmp_dir("mig")

    File.mkdir_p!(Path.join(dir, "priv/repo/tenant_migrations"))

    literal_mig = """
    defmodule MyApp.Repo.TenantMigrations.AddCases do
      use Ecto.Migration
      def change do
        alter table(:cases) do
          add :status, :string
        end
      end
    end
    """

    File.write!(Path.join(dir, "priv/repo/tenant_migrations/001_cases.exs"), literal_mig)

    classified =
      DiffClassifier.classify(["priv/repo/tenant_migrations/001_cases.exs"], cwd: dir)

    assert classified.full_fallback_reason == nil
    assert classified.db_tables == ["cases"]

    dynamic_mig = """
    defmodule MyApp.Repo.TenantMigrations.DynamicRls do
      use Ecto.Migration
      def up do
        alter table(:cases), do: add(:x, :string)
        execute("ALTER TABLE \#{prefix()}.secrets ENABLE ROW LEVEL SECURITY")
      end
    end
    """

    File.write!(Path.join(dir, "priv/repo/tenant_migrations/002_dynamic.exs"), dynamic_mig)

    dyn_classified =
      DiffClassifier.classify(["priv/repo/tenant_migrations/002_dynamic.exs"], cwd: dir)

    assert dyn_classified.full_fallback_reason =~ "dynamic or unparseable migration"
  end

  test "MigrationDiff fails closed on reassigned @attrs, runtime helper args, repo.query!, and recursion" do
    reassigned_attr = """
    defmodule MyApp.Repo.Migrations.ReassignedAttr do
      use Ecto.Migration
      @tbl "users"
      @tbl "admins"
      def up do
        execute("ALTER TABLE \#{@tbl} ADD COLUMN x int")
      end
    end
    """

    assert DiffClassifier.extract_migration_tables(reassigned_attr) == []

    runtime_helper_arg = """
    defmodule MyApp.Repo.Migrations.RuntimeArg do
      use Ecto.Migration
      def up do
        drop_invalid_index(System.get_env("IDX"))
        create index(:users, [:email])
      end
      defp drop_invalid_index(idx), do: execute("DROP INDEX IF EXISTS \#{idx}")
    end
    """

    assert DiffClassifier.extract_migration_tables(runtime_helper_arg) == []

    repo_query_in_helper = """
    defmodule MyApp.Repo.Migrations.HelperQuery do
      use Ecto.Migration
      def up do
        create index(:users, [:email])
        backfill()
      end
      defp backfill, do: repo().query!("UPDATE users SET active = true")
    end
    """

    assert DiffClassifier.extract_migration_tables(repo_query_in_helper) == []

    recursive_helper = """
    defmodule MyApp.Repo.Migrations.RecursiveHelper do
      use Ecto.Migration
      def up, do: loop("a")
      defp loop(x), do: loop(x)
    end
    """

    assert DiffClassifier.extract_migration_tables(recursive_helper) == []
  end

  test "Recorder collector survives non-String.Chars config keys without crashing host process" do
    {_res, rec} =
      Recorder.record([apps: [:laser_beam_tia]], fn ->
        :application.get_env(:laser_beam_tia_test_app, {MyMod, :tuple_key})
      end)

    assert "laser_beam_tia_test_app:{MyMod, :tuple_key}" in rec.config_keys
  end

  test "FunctionDiff fails closed on lexical reordering, @compile :inline, unquote, and added def" do
    base = """
    defmodule MyApp.Order do
      @val 1
      def a, do: @val
      @val 2
      def b, do: @val
    end
    """

    reordered = """
    defmodule MyApp.Order do
      @val 1
      @val 2
      def a, do: @val
      def b, do: @val
    end
    """

    assert {:ok, %{modules: ["MyApp.Order"], functions: []}} =
             FunctionDiff.diff_sources(base, reordered)

    inline_before = """
    defmodule MyApp.Fast do
      @compile {:inline, helper: 1}
      def run(x), do: helper(x)
      defp helper(x), do: x + 1
    end
    """

    inline_after = String.replace(inline_before, "x + 1", "x + 2")

    assert {:ok, %{modules: ["MyApp.Fast"], functions: []}} =
             FunctionDiff.diff_sources(inline_before, inline_after)

    added_def_before = """
    defmodule MyApp.Callbacks do
      def existing, do: :ok
    end
    """

    added_def_after = """
    defmodule MyApp.Callbacks do
      def existing, do: :ok
      def optional_cb, do: :added
    end
    """

    assert {:ok, %{modules: ["MyApp.Callbacks"], functions: []}} =
             FunctionDiff.diff_sources(added_def_before, added_def_after)

    unquote_before = """
    defmodule MyApp.Dynamic do
      def unquote(:hello)(), do: 1
    end
    """

    unquote_after = String.replace(unquote_before, ": 1", ": 2")

    assert {:ok, %{modules: ["MyApp.Dynamic"], functions: []}} =
             FunctionDiff.diff_sources(unquote_before, unquote_after)
  end

  test "AstHelpers handles Elixir. root prefix and nested defimpl with implicit for: and __MODULE__" do
    src = """
    defmodule Elixir.MyApp.Outer do
      defmodule Elixir.TopLevel do
      end

      defimpl String.Chars do
        def to_string(_), do: "outer"
      end

      defimpl Inspect, for: __MODULE__ do
        def inspect(_, _), do: "#Outer<>"
      end
    end
    """

    mods = DiffClassifier.extract_modules(src)
    assert "MyApp.Outer" in mods
    assert "TopLevel" in mods
    refute "MyApp.Outer.Elixir.TopLevel" in mods
    assert "String.Chars" in mods
    assert "String.Chars.MyApp.Outer" in mods
    assert "Inspect.MyApp.Outer" in mods
  end

  test "ConfigDiff blocks piggyback bypasses, handles rebinding swaps, and ignores pure comments" do
    base = """
    import Config
    x = 1
    config :my_app, :a, x
    x = 2
    config :my_app, :b, x
    if config_env() == :test do
      config :my_app, :guarded, true
    end
    """

    # Pure comment edit emits 0 keys and NO fallback
    assert {:ok, []} =
             DiffClassifier.diff_config_sources("config/test.exs", base, base <> "# hi\n")

    # Piggybacking an edited `if` block alongside a normal key edit MUST fail closed
    piggyback =
      base
      |> String.replace("x = 1", "x = 10")
      |> String.replace(":guarded, true", ":guarded, false")

    assert {:fallback, reason} =
             DiffClassifier.diff_config_sources("config/test.exs", base, piggyback)

    assert reason =~ "opaque config change"

    # Non-test config_env() blocks in config/runtime.exs do not force test fallbacks,
    # while adding an `else:` branch or editing a `:test` branch still fails closed.
    runtime_base = """
    import Config

    if config_env() == :prod do
      config :my_app, :metrics_port, 9568
    end

    if config_env() != :test do
      config :my_app, :sys1_url, System.get_env("SYS1_URL")
    end
    """

    runtime_prod_edit = """
    import Config

    if config_env() == :prod do
      config :my_app, :metrics_port, String.to_integer(System.get_env("METRICS_PORT") || "9568")
      config :my_app, :extra_prod_opt, true
    end

    if config_env() != :test do
      config :my_app, :sys1_url, System.get_env("SYS1_URL") || "https://example.test"
    end

    if config_env() in [:dev, :prod] do
      config :my_app, :non_test_only, true
    end

    unless config_env() == :test do
      config :my_app, :also_non_test, true
    end
    """

    assert {:ok, []} =
             DiffClassifier.diff_config_sources(
               "config/runtime.exs",
               runtime_base,
               runtime_prod_edit
             )

    runtime_with_else =
      runtime_base <>
        """
        if config_env() == :prod do
          config :my_app, :a, 1
        else
          config :my_app, :a, 2
        end
        """

    assert {:fallback, else_reason} =
             DiffClassifier.diff_config_sources(
               "config/runtime.exs",
               runtime_base,
               runtime_with_else
             )

    assert else_reason =~ "opaque config change"

    # Rebinding swap invalidates both dependent keys
    rebinding_base = """
    import Config
    x = 1
    config :my_app, :a, x
    x = 2
    config :my_app, :b, x
    """

    rebinding_swap = """
    import Config
    x = 2
    config :my_app, :a, x
    x = 1
    config :my_app, :b, x
    """

    assert {:ok, ["my_app:a", "my_app:b"]} =
             DiffClassifier.diff_config_sources("config/test.exs", rebinding_base, rebinding_swap)

    # base_ref: nil on config/test.exs fails closed
    dir = make_tmp_dir("cfg_nil")
    File.mkdir_p!(Path.join(dir, "config"))
    File.write!(Path.join(dir, "config/test.exs"), "import Config\nconfig :my_app, :a, 1\n")

    res = DiffClassifier.classify(["config/test.exs"], cwd: dir)
    assert res.full_fallback_reason =~ "config changed without base_ref"

    # config/prod.exs does not trigger a test-env fallback
    File.write!(Path.join(dir, "config/prod.exs"), "import Config\nconfig :my_app, :prod, 1\n")
    prod_res = DiffClassifier.classify(["config/prod.exs"], cwd: dir)
    assert prod_res.full_fallback_reason == nil
  end

  test "DiffClassifier fails closed on macro/using edits in test/support/*.ex while staying selective on runtime helper body edits" do
    dir = make_tmp_dir("test_support_macro")
    File.mkdir_p!(Path.join(dir, "test/support"))

    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: dir)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir)

    case_path = Path.join(dir, "test/support/my_case.ex")

    File.write!(case_path, """
    defmodule MyApp.MyCase do
      use ExUnit.CaseTemplate

      using do
        quote do
          import MyApp.MyCase
        end
      end

      defmacro assert_custom(val) do
        quote do
          assert unquote(val) == :ok
        end
      end

      def helper(x), do: x + 1
    end
    """)

    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "base"], cd: dir)

    # 1. Pure runtime `def helper/1` body edit stays selective (no full fallback)
    File.write!(case_path, """
    defmodule MyApp.MyCase do
      use ExUnit.CaseTemplate

      using do
        quote do
          import MyApp.MyCase
        end
      end

      defmacro assert_custom(val) do
        quote do
          assert unquote(val) == :ok
        end
      end

      def helper(x), do: x + 2
    end
    """)

    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "edit runtime helper"], cd: dir)

    selective =
      DiffClassifier.classify(["test/support/my_case.ex"],
        cwd: dir,
        base_ref: "HEAD~1",
        head_ref: "HEAD"
      )

    assert selective.full_fallback_reason == nil
    assert selective.functions == ["MyApp.MyCase.helper/1"]

    # 2. Editing the `defmacro` body fails closed because `*_test.exs` files are not in compile.elixir
    File.write!(case_path, """
    defmodule MyApp.MyCase do
      use ExUnit.CaseTemplate

      using do
        quote do
          import MyApp.MyCase
        end
      end

      defmacro assert_custom(val) do
        quote do
          assert unquote(val) == :updated
        end
      end

      def helper(x), do: x + 2
    end
    """)

    {_, 0} = System.cmd("git", ["add", "."], cd: dir)
    {_, 0} = System.cmd("git", ["commit", "-q", "-m", "edit macro"], cd: dir)

    macro_fallback =
      DiffClassifier.classify(["test/support/my_case.ex"],
        cwd: dir,
        base_ref: "HEAD~1",
        head_ref: "HEAD"
      )

    assert macro_fallback.full_fallback_reason =~ "test support macro changed"
  end

  test "DiffClassifier checks repo-root CI fallbacks even under :subdir" do
    res =
      DiffClassifier.classify(
        [".github/workflows/ci.yml", "apps/engine/lib/a.ex"],
        subdir: "apps/engine"
      )

    assert res.full_fallback_reason =~ ".github/workflows/ci.yml"
  end

  test "Selector fails closed on empty manifest, parses operator MFAs, and guards disjoint?/2" do
    assert Identifiers.mfa_module("MyApp.Math.//2") == "MyApp.Math"
    assert Identifiers.mfa_module("MyApp.Range.../2") == "MyApp.Range"

    empty_manifest = Manifest.new(%{})

    sel =
      Selector.select(empty_manifest, %{
        full_fallback_reason: nil,
        modules: [],
        functions: [],
        config_keys: [],
        db_tables: [],
        files: [],
        test_files: [],
        changed_files: []
      })

    assert sel.mode == :full_fallback
    assert sel.fallback_reason =~ "empty manifest"

    # PR A has uncovered_functions and PR B adds a new_test_file -> NOT disjoint!
    pr_a = %{
      mode: :selective,
      selected_units: [],
      selected_test_files: [],
      new_test_files: [],
      uncovered_functions: ["MyApp.Secret.run/0"]
    }

    pr_b = %{
      mode: :selective,
      selected_units: [],
      selected_test_files: ["test/new_secret_test.exs"],
      new_test_files: ["test/new_secret_test.exs"],
      uncovered_functions: []
    }

    assert Selector.disjoint?(pr_a, pr_b) == false
  end

  test "Git rejects option-injection refs and Manifest.read validates malformed JSON schemas" do
    dir = make_tmp_dir("git_sec")
    pwn_path = Path.join(dir, "pwned")

    assert {:fallback, reason1} = Git.changed_files(dir, "--quiet", "HEAD", false)
    assert reason1 =~ "invalid git ref"

    assert {:fallback, reason2} = Git.changed_files(dir, "--output=#{pwn_path}", nil, true)
    assert reason2 =~ "invalid git ref"
    refute File.exists?(pwn_path)

    bad_unit = Path.join(dir, "bad_unit.json")
    File.write!(bad_unit, ~s({"version": 3, "units": {"a": "not_a_map"}}))
    assert {:error, {:invalid_unit, "a", :expected_map}} = Manifest.read(bad_unit)

    bad_ver = Path.join(dir, "bad_ver.json")
    File.write!(bad_ver, ~s({"version": 999, "units": {}}))
    assert {:error, {:unsupported_manifest_version, 999}} = Manifest.read(bad_ver)

    bad_mods = Path.join(dir, "bad_mods.json")
    File.write!(bad_mods, ~s({"version": 3, "units": {"a": {"modules": [{}]}} }))
    assert {:error, {:invalid_unit, "a", :expected_string_list}} = Manifest.read(bad_mods)
  end

  test "CLI tasks reject unknown flags and PerFile handles glob metacharacters in dir paths" do
    assert_raise Mix.Error, ~r/unknown or invalid option/, fn ->
      SelectTask.run(["--working_tree", "--manifest", "nope.json"])
    end

    dir = make_tmp_dir("glob_[1]")
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/sample_test.exs"), "")

    assert PerFile.expand_test_files(["test"], cwd: dir) == ["test/sample_test.exs"]
  end

  test "Manifest.patch and mix laser_beam_tia.merge --patch replace updated entries and prune deleted tests" do
    dir = make_tmp_dir("patch")
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/kept_test.exs"), "")
    File.write!(Path.join(dir, "test/updated_test.exs"), "")

    base =
      Manifest.new(
        %{
          "test/kept_test.exs" => %{
            modules: ["MyApp.Kept"],
            functions: ["MyApp.Kept.run/0"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/kept_test.exs"],
            duration_ms: 10
          },
          "test/updated_test.exs" => %{
            modules: ["MyApp.Stale", "MyApp.Active"],
            functions: ["MyApp.Stale.old/0", "MyApp.Active.go/0"],
            config_keys: [],
            db_tables: ["old_table"],
            files_read: [],
            test_files: ["test/updated_test.exs"],
            duration_ms: 20
          },
          "test/deleted_test.exs" => %{
            modules: ["MyApp.Gone"],
            functions: [],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/deleted_test.exs"],
            duration_ms: 5
          }
        },
        git_sha: "old_sha",
        compile_dependents: %{"MyApp.StaleMacro" => ["MyApp.Gone"]}
      )

    delta =
      Manifest.new(
        %{
          "test/updated_test.exs" => %{
            modules: ["MyApp.Active"],
            functions: ["MyApp.Active.go/0"],
            config_keys: [],
            db_tables: ["new_table"],
            files_read: [],
            test_files: ["test/updated_test.exs"],
            duration_ms: 15
          }
        },
        git_sha: "new_sha",
        compile_dependents: %{"MyApp.FreshMacro" => ["MyApp.Active"]}
      )

    base_path = Path.join(dir, "base.json")
    delta_path = Path.join(dir, "delta.json")
    out_path = Path.join(dir, "out.json")
    Manifest.write!(base, base_path)
    Manifest.write!(delta, delta_path)

    ExUnit.CaptureIO.capture_io(fn ->
      Merge.run([
        "--patch",
        "--base",
        base_path,
        "--prune-missing",
        "--cwd",
        dir,
        "--out",
        out_path,
        delta_path
      ])
    end)

    assert {:ok, patched} = Manifest.read(out_path)
    assert patched.git_sha == "new_sha"

    assert Map.keys(patched.units) |> Enum.sort() == [
             "test/kept_test.exs",
             "test/updated_test.exs"
           ]

    # Replaced (not unioned!) so stale edges vanished cleanly
    assert patched.units["test/updated_test.exs"].modules == ["MyApp.Active"]
    assert patched.units["test/updated_test.exs"].db_tables == ["new_table"]
    assert patched.compile_dependents == %{"MyApp.FreshMacro" => ["MyApp.Active"]}
  end

  test "mix laser_beam_tia.init updates .gitignore idempotently and generates self-updating GitHub workflow" do
    dir = make_tmp_dir("init")
    File.write!(Path.join(dir, ".gitignore"), "_build/\n")
    File.write!(Path.join(dir, "mix.exs"), "def deps, do: [{:ecto_sql, \"~> 3.13\"}]\n")

    ExUnit.CaptureIO.capture_io(fn ->
      Init.run([
        "--ci",
        "github",
        "--rebuild-schedule",
        "weekly",
        "--always-run",
        "test/arch_test.exs",
        "--cwd",
        dir
      ])
    end)

    gitignore = File.read!(Path.join(dir, ".gitignore"))
    assert gitignore =~ ".laser_beam_tia/"

    wf = File.read!(Path.join(dir, ".github/workflows/laser_beam_tia.yml"))
    assert wf =~ "23 8 * * 0"
    assert wf =~ "concurrency:"
    assert wf =~ "postgres:17"
    assert wf =~ "mix ecto.create --quiet"
    assert wf =~ "--fail-closed"
    assert wf =~ "--base-from-manifest"
    assert wf =~ "--files-from .laser_beam_tia/selected.txt"
    assert wf =~ "mix laser_beam_tia.merge --patch"
    assert wf =~ "--prune-missing"
    assert wf =~ "--always-run \"test/arch_test.exs\""
    assert wf =~ "${{ github.run_id }}-${{ github.run_attempt }}"

    # --fail-closed emits ALL and writes summary even when cached manifest is missing/corrupt
    summary_path = Path.join(dir, "summary.md")

    out =
      ExUnit.CaptureIO.capture_io(fn ->
        SelectTask.run([
          "--manifest",
          Path.join(dir, "missing.json"),
          "--fail-closed",
          "--summary-out",
          summary_path,
          "--format",
          "files"
        ])
      end)

    assert String.trim(out) == "ALL"
    assert File.read!(summary_path) =~ "Full Fallback"

    # Second run is idempotent and does not duplicate .gitignore entry
    ExUnit.CaptureIO.capture_io(fn ->
      Init.run(["--ci", "github", "--cwd", dir])
    end)

    gitignore2 = File.read!(Path.join(dir, ".gitignore"))
    assert length(String.split(gitignore2, ".laser_beam_tia/")) == 2

    assert_raise Mix.Error, ~r/invalid --rebuild-schedule/, fn ->
      Init.run(["--ci", "github", "--rebuild-schedule", "hourly", "--cwd", dir])
    end
  end

  test "mix laser_beam_tia.record accepts --partitions and ExUnit flags before --" do
    dir = make_tmp_dir("record_partitions")
    out_path = Path.join(dir, "manifest.json")
    prev = System.get_env("MIX_TEST_PARTITION")
    System.delete_env("MIX_TEST_PARTITION")

    on_exit(fn ->
      if prev,
        do: System.put_env("MIX_TEST_PARTITION", prev),
        else: System.delete_env("MIX_TEST_PARTITION")
    end)

    assert_raise Mix.Error, ~r/--partitions 8 requires MIX_TEST_PARTITION/, fn ->
      Mix.Tasks.LaserBeamTia.Record.run([
        "--per-file",
        "--partitions",
        "8",
        "--no-compile",
        "--no-deps-check",
        "--out",
        out_path,
        "--",
        "test/"
      ])
    end
  end

  test "factored compile_dependents + runtime_dependents expands compile-connected chains without promoting function edits" do
    compile_deps = %{
      "MyApp.Macro" => ["MyApp.Consumer"],
      "MyApp.Consumer" => ["MyApp.Downstream"]
    }

    runtime_deps = %{"MyApp.Helper" => ["MyApp.Mid"], "MyApp.Mid" => ["MyApp.Macro"]}

    expanded =
      LaserBeamTia.CompilerGraph.expand_compile_dependents(
        ["MyApp.Helper"],
        compile_deps,
        runtime_deps
      )

    # Reaches Consumer + Downstream via compile-connected chain, WITHOUT adding Mid or Macro
    assert expanded == ["MyApp.Consumer", "MyApp.Downstream", "MyApp.Helper"]

    manifest =
      Manifest.new(
        %{
          "test/helper_other_fun_test.exs" => %{
            modules: ["MyApp.Helper"],
            functions: ["MyApp.Helper.untouched/0"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/helper_other_fun_test.exs"]
          },
          "test/helper_target_fun_test.exs" => %{
            modules: ["MyApp.Helper"],
            functions: ["MyApp.Helper.target/1"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/helper_target_fun_test.exs"]
          },
          "test/consumer_test.exs" => %{
            modules: ["MyApp.Consumer"],
            functions: ["MyApp.Consumer.go/0"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/consumer_test.exs"]
          }
        },
        compile_dependents: compile_deps,
        runtime_dependents: runtime_deps
      )

    classification = %{
      modules: [],
      functions: ["MyApp.Helper.target/1"],
      config_keys: [],
      db_tables: [],
      files: [],
      test_files: [],
      changed_files: ["lib/my_app/helper.ex"],
      full_fallback_reason: nil
    }

    sel = LaserBeamTia.Selector.select(manifest, classification)
    # Function-only edit in Helper selects helper_target_fun_test + consumer_test,
    # NOT helper_other_fun_test!
    assert sel.selected_units == ["test/consumer_test.exs", "test/helper_target_fun_test.exs"]
  end

  test "Manifest.write!/2 and read/1 support transparent .json.gz compression" do
    dir = make_tmp_dir("gzip_manifest")
    gz_path = Path.join(dir, "manifest.json.gz")

    manifest =
      Manifest.new(
        %{
          "test/a_test.exs" => %{
            modules: ["MyApp.Billing"],
            functions: ["MyApp.Billing.charge/2"],
            config_keys: ["my_app:stripe"],
            db_tables: ["invoices"],
            files_read: [],
            test_files: ["test/a_test.exs"],
            duration_ms: 42
          }
        },
        git_sha: "abc123",
        compile_dependents: %{"MyApp.Macro" => ["MyApp.Billing"]}
      )

    Manifest.write!(manifest, gz_path)
    assert <<0x1F, 0x8B, _::binary>> = File.read!(gz_path)
    assert {:ok, loaded} = Manifest.read(gz_path)
    assert loaded.git_sha == "abc123"
    assert loaded.units["test/a_test.exs"].functions == ["MyApp.Billing.charge/2"]
    assert loaded.compile_dependents == %{"MyApp.Macro" => ["MyApp.Billing"]}
  end

  defp make_tmp_dir(tag) do
    dir =
      Path.join(System.tmp_dir!(), "laser_beam_tia_#{tag}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end
end
