defmodule LaserBeamTiaTest do
  use ExUnit.Case, async: false

  alias LaserBeamTia.{
    CompilerGraph,
    DiffClassifier,
    FunctionDiff,
    GitBlobs,
    Manifest,
    PerFile,
    Recorder,
    Selector
  }

  describe "Manifest" do
    test "writes, reads, and merges partial unit manifests and compile_dependents cleanly" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "laser_beam_tia_manifest_#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(dir) end)

      m1 =
        Manifest.new(
          %{
            "unit_a" => %{
              modules: ["MyApp.Alpha", "MyApp.Shared"],
              config_keys: ["my_app:feature_a"],
              db_tables: ["users"],
              files_read: ["priv/data/a.json"],
              test_files: ["test/alpha_test.exs"]
            }
          },
          git_sha: "abc123",
          compile_dependents: %{"MyApp.Macros" => ["MyApp.Alpha"]}
        )

      m2 =
        Manifest.new(
          %{
            "unit_b" => %{
              modules: ["MyApp.Beta"],
              config_keys: ["my_app:feature_b"],
              db_tables: ["orders"],
              files_read: ["priv/data/b.json"],
              test_files: ["test/beta_test.exs"]
            }
          },
          git_sha: "abc123",
          compile_dependents: %{"MyApp.Macros" => ["MyApp.Beta"]}
        )

      p1 = Path.join(dir, "a.json")
      p2 = Path.join(dir, "b.json")
      merged_path = Path.join(dir, "merged.json")

      Manifest.write!(m1, p1)
      Manifest.write!(m2, p2)

      assert {:ok, r1} = Manifest.read(p1)
      assert {:ok, r2} = Manifest.read(p2)

      merged = Manifest.merge([r1, r2])
      Manifest.write!(merged, merged_path)
      assert {:ok, reread} = Manifest.read(merged_path)

      assert reread.version == 3
      assert reread.git_sha == "abc123"
      assert Map.keys(reread.units) |> Enum.sort() == ["unit_a", "unit_b"]
      assert reread.compile_dependents["MyApp.Macros"] == ["MyApp.Alpha", "MyApp.Beta"]
    end
  end

  describe "Recorder" do
    test "captures modules via OTP 27+ JIT function_counters, config keys, and files" do
      Application.put_env(:laser_beam_tia, :sample_breaker_key, 42)
      on_exit(fn -> Application.delete_env(:laser_beam_tia, :sample_breaker_key) end)

      {val, rec} =
        Recorder.record([apps: [:laser_beam_tia]], fn ->
          _ = Manifest.new(%{})
          _ = File.read!("mix.exs")
          Application.get_env(:laser_beam_tia, :sample_breaker_key)
        end)

      assert val == 42
      assert "LaserBeamTia.Manifest" in rec.modules
      assert "LaserBeamTia.Manifest.new/1" in rec.functions
      refute "LaserBeamTia.Manifest.merge/2" in rec.functions
      assert "laser_beam_tia:sample_breaker_key" in rec.config_keys
      assert "mix.exs" in rec.files_read
    end

    test "captures modules, config keys, and file reads from spawned Task processes" do
      Application.put_env(:laser_beam_tia, :spawned_breaker_key, :ok)
      on_exit(fn -> Application.delete_env(:laser_beam_tia, :spawned_breaker_key) end)

      {val, rec} =
        Recorder.record([apps: [:laser_beam_tia]], fn ->
          Task.async(fn ->
            _ = Manifest.new(%{})
            _ = File.read!(".formatter.exs")
            Application.get_env(:laser_beam_tia, :spawned_breaker_key)
          end)
          |> Task.await()
        end)

      assert val == :ok
      assert "LaserBeamTia.Manifest" in rec.modules
      assert "laser_beam_tia:spawned_breaker_key" in rec.config_keys
      assert ".formatter.exs" in rec.files_read
    end

    test "enriches executed modules with compile_env keys and @external_resource files" do
      graph = %{
        compile_dependents: %{},
        compile_env_by_module: %{"LaserBeamTia.Manifest" => ["my_app:baked_limit"]},
        external_resources_by_module: %{"LaserBeamTia.Manifest" => ["priv/data/seed.tsv"]}
      }

      {_, rec} =
        Recorder.record([apps: [:laser_beam_tia], compiler_graph: graph], fn ->
          Manifest.new(%{})
        end)

      assert "my_app:baked_limit" in rec.config_keys
      assert "priv/data/seed.tsv" in rec.files_read
    end

    test "extract_tables parses SQL SELECT/JOIN/INSERT/UPDATE/ALTER/TRUNCATE/INDEX including schema and ONLY" do
      sql =
        ~s(SELECT c0."id" FROM "public"."check_runs" AS c0 JOIN public.check_run_answers AS a1 ON a1."check_run_id" = c0."id")

      assert Recorder.extract_tables(sql) == ["check_runs", "check_run_answers"]
      assert Recorder.extract_tables("UPDATE ONLY findings SET mark = 'flagged'") == ["findings"]
      assert Recorder.extract_tables("TRUNCATE TABLE public.audit_logs") == ["audit_logs"]

      assert Recorder.extract_tables(
               "CREATE UNIQUE INDEX CONCURRENTLY idx_u ON public.users (email)"
             ) ==
               ["users"]

      assert Recorder.extract_tables("SELECT * FROM \"schema_migrations\"") == []
    end

    test "captures Code.eval_file and coexists cleanly with other tracers on OTP 27+" do
      dir =
        Path.join(System.tmp_dir!(), "laser_beam_tia_code_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      script = Path.join(dir, "sample_script.exs")
      File.write!(script, "1 + 1\n")
      on_exit(fn -> File.rm_rf!(dir) end)

      {val, rec} =
        Recorder.record([apps: [:laser_beam_tia], cwd: dir], fn ->
          {res, _} = Code.eval_file(script)
          res
        end)

      assert val == 2
      assert "sample_script.exs" in rec.files_read
    end

    test "captures SQL tables from raw Postgrex.query/query! trace events" do
      session = Recorder.start(apps: [:laser_beam_tia])

      try do
        send(
          session.tracer.collector,
          {:trace, self(), :call, {Postgrex, :query!, 3},
           "SELECT id FROM public.doc_documents JOIN doc_pages ON true"}
        )

        rec = Recorder.snapshot(session)
        assert "doc_documents" in rec.db_tables
        assert "doc_pages" in rec.db_tables
      after
        _ = Recorder.stop(session)
      end
    end

    test "reset/1 and snapshot/2 isolate sequential recordings with zero cross-talk on both backends" do
      Application.put_env(:laser_beam_tia, :iso_key_a, 1)
      Application.put_env(:laser_beam_tia, :iso_key_b, 2)

      on_exit(fn ->
        Application.delete_env(:laser_beam_tia, :iso_key_a)
        Application.delete_env(:laser_beam_tia, :iso_key_b)
      end)

      for backend <- [:function_counters, :call_count] do
        if backend == :call_count or Recorder.function_counters_supported?() do
          session = Recorder.start(apps: [:laser_beam_tia], counter_backend: backend)

          try do
            Recorder.reset(session)
            _ = Manifest.new(%{})
            _ = File.exists?("mix.exs")
            _ = Application.get_env(:laser_beam_tia, :iso_key_a)
            snap_a = Recorder.snapshot(session, test_files: ["test/a_test.exs"])

            Recorder.reset(session)
            _ = GitBlobs.batch_read([], ".")
            _ = File.regular?(".formatter.exs")
            _ = Application.get_all_env(:laser_beam_tia)
            snap_b = Recorder.snapshot(session, test_files: ["test/b_test.exs"])

            assert "LaserBeamTia.Manifest" in snap_a.modules
            refute "LaserBeamTia.GitBlobs" in snap_a.modules
            assert "laser_beam_tia:iso_key_a" in snap_a.config_keys
            refute "laser_beam_tia:*" in snap_a.config_keys
            assert "mix.exs" in snap_a.files_read
            refute ".formatter.exs" in snap_a.files_read

            assert "LaserBeamTia.GitBlobs" in snap_b.modules
            refute "LaserBeamTia.Manifest" in snap_b.modules
            assert "laser_beam_tia:*" in snap_b.config_keys
            refute "laser_beam_tia:iso_key_a" in snap_b.config_keys
            assert ".formatter.exs" in snap_b.files_read
            refute "mix.exs" in snap_b.files_read
          after
            _ = Recorder.stop(session)
          end
        end
      end
    end
  end

  describe "PerFile" do
    test "records isolated per-file dependency maps inside one BEAM VM without cross-talk" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "laser_beam_tia_per_file_#{System.unique_integer([:positive])}"
        )

      test_dir = Path.join(dir, "test")
      File.mkdir_p!(test_dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      # Write two fixture data files inside the repo root (`dir`) and two test files referencing
      # disjoint modules and fixture files.
      File.write!(Path.join(dir, "alpha.txt"), "alpha")
      File.write!(Path.join(dir, "beta.txt"), "beta")

      uid = System.unique_integer([:positive])
      alpha_test = Path.join(test_dir, "alpha_test.exs")
      beta_test = Path.join(test_dir, "beta_test.exs")

      File.write!(alpha_test, """
      defmodule LaserBeamTiaPerFileAlpha#{uid}Test do
        use ExUnit.Case, async: false
        test "touches Manifest and alpha.txt" do
          _ = LaserBeamTia.Manifest.new(%{})
          assert File.read!(#{inspect(Path.join(dir, "alpha.txt"))}) == "alpha"
        end
      end
      """)

      File.write!(beta_test, """
      defmodule LaserBeamTiaPerFileBeta#{uid}Test do
        use ExUnit.Case, async: false
        test "touches GitBlobs and beta.txt" do
          assert LaserBeamTia.GitBlobs.batch_read([], ".") == %{}
          assert File.read!(#{inspect(Path.join(dir, "beta.txt"))}) == "beta"
        end
      end
      """)

      expanded = PerFile.expand_test_files([test_dir], cwd: dir)
      assert expanded == ["test/alpha_test.exs", "test/beta_test.exs"]

      result =
        PerFile.record_files(expanded,
          apps: [:laser_beam_tia],
          cwd: dir,
          git_sha: "deadbeef",
          test_helpers: []
        )

      assert result.counts.total == 2
      assert result.counts.failures == 0
      assert result.failed_files == []
      assert result.manifest.git_sha == "deadbeef"

      alpha_entry = result.manifest.units["test/alpha_test.exs"]
      beta_entry = result.manifest.units["test/beta_test.exs"]

      assert "LaserBeamTia.Manifest" in alpha_entry.modules
      refute "LaserBeamTia.GitBlobs" in alpha_entry.modules
      assert "alpha.txt" in alpha_entry.files_read
      refute "beta.txt" in alpha_entry.files_read

      assert "LaserBeamTia.GitBlobs" in beta_entry.modules
      refute "LaserBeamTia.Manifest" in beta_entry.modules
      assert "beta.txt" in beta_entry.files_read
      refute "alpha.txt" in beta_entry.files_read
    end

    test "a test helper's single :exclude tag reaches tests as a list, as under mix test" do
      result = record_with_single_exclude_tag([])

      assert result.counts.failures == 0
      assert result.counts.excluded == 1
    end

    test "command-line :exclude tags merge with a test helper's single :exclude tag" do
      result = record_with_single_exclude_tag(exclude: [:tia_cli_excluded])

      assert result.counts.failures == 0
      assert result.counts.excluded == 2
    end
  end

  describe "CompilerGraph" do
    test "expands compile-time dependents transitively without cycling" do
      deps = %{
        "MyApp.Macro" => ["MyApp.Base", "MyApp.Helper"],
        "MyApp.Base" => ["MyApp.Resource", "MyApp.Macro"],
        "MyApp.Resource" => ["MyApp.Service"]
      }

      assert CompilerGraph.expand_compile_dependents(["MyApp.Macro"], deps) == [
               "MyApp.Base",
               "MyApp.Helper",
               "MyApp.Macro",
               "MyApp.Resource",
               "MyApp.Service"
             ]
    end
  end

  describe "DiffClassifier & GitBlobs" do
    test "extracts top-level, nested, protocol, impl, and __MODULE__ definitions safely" do
      src = """
      defmodule MyApp.Foo do
        defmodule Nested do
          def bar, do: :ok
        end
        defmodule __MODULE__.Dynamic do
          def baz, do: :ok
        end
      end

      defprotocol MyApp.Renderable do
        def render(x)
      end

      defimpl MyApp.Renderable, for: MyApp.Foo do
        def render(_), do: "ok"
      end
      """

      assert DiffClassifier.extract_modules(src) == [
               "MyApp.Foo",
               "MyApp.Foo.Dynamic",
               "MyApp.Foo.Nested",
               "MyApp.Renderable",
               "MyApp.Renderable.MyApp.Foo"
             ]
    end

    test "extracts exact config entries and propagates local variable bindings" do
      src = """
      import Config
      pool = 10
      config :grimoire, :full_day_clock, true
      config :grimoire, Grimoire.Repo, pool_size: pool
      config :grimoire, a: 1, b: 2
      """

      assert {:ok, entries} = DiffClassifier.extract_config_entries(src)
      assert Map.has_key?(entries, "grimoire:full_day_clock")
      assert entries["grimoire:Grimoire.Repo"] =~ "pool=10"
      assert Map.has_key?(entries, "grimoire:a")
      assert Map.has_key?(entries, "grimoire:b")
    end

    test "extracts Postgres table names from Ecto migrations" do
      src = """
      defmodule MyApp.Repo.Migrations.AddColumns do
        use Ecto.Migration
        def change do
          alter table(:owner_calls) do
            add :note, :text
          end
          create index(:call_questions, [:owner_call_id])
          execute "ALTER TABLE public.stranger_calls ADD COLUMN count int"
        end
      end
      """

      assert DiffClassifier.extract_migration_tables(src) == [
               "call_questions",
               "owner_calls",
               "stranger_calls"
             ]
    end

    test "resolves static ~S sigils, @constants, views, and single-file defp helpers in migrations" do
      src = ~S'''
      defmodule MyApp.Repo.Migrations.AddExpressionIndexes do
        use Ecto.Migration
        @disable_ddl_transaction true
        @calls_idx "call_log_calls_staff_idx"
        @leads_idx "leads_staff_idx"

        def up do
          drop_invalid_index(@calls_idx)
          drop_invalid_index(@leads_idx)

          execute(~S"""
          CREATE INDEX CONCURRENTLY IF NOT EXISTS call_log_calls_staff_idx
          ON call_log_calls (tenant_id, started_at DESC)
          """)

          execute("""
          CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@leads_idx}
          ON leads (tenant_id, received_at DESC)
          """)

          execute("""
          CREATE OR REPLACE VIEW staff_summary AS
          SELECT id FROM call_log_calls
          #{lateral_join("notes")}
          """)
        end

        def down do
          execute("DROP VIEW IF EXISTS staff_summary")
          execute("DROP INDEX CONCURRENTLY IF EXISTS #{@leads_idx}")
          execute("DROP INDEX CONCURRENTLY IF EXISTS #{@calls_idx}")
        end

        defp drop_invalid_index(index_name) do
          flush()

          execute("""
          DO $$
          BEGIN
            IF EXISTS (
              SELECT 1 FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
              WHERE c.relname = '#{index_name}' AND NOT i.indisvalid
            ) THEN
              EXECUTE 'DROP INDEX IF EXISTS #{index_name}';
            END IF;
          END $$;
          """)
        end

        defp lateral_join(tbl) do
          "LEFT JOIN LATERAL (SELECT * FROM #{tbl}) l ON true"
        end
      end
      '''

      assert DiffClassifier.extract_migration_tables(src) == [
               "call_log_calls",
               "leads",
               "notes",
               "staff_summary"
             ]
    end

    test "honors ignore_fallback_paths while keeping ignored files in classification.files" do
      classified =
        DiffClassifier.classify(
          [
            ".github/workflows/infra-cost-watch.yml",
            "apps/engine/test/support/credo_baseline.exs"
          ],
          subdir: "apps/engine",
          ignore_fallback_paths: [
            ".github/workflows/infra-cost-watch.yml",
            "test/support/credo_baseline.exs"
          ]
        )

      assert classified.full_fallback_reason == nil
      assert classified.files == ["test/support/credo_baseline.exs"]

      # Non-ignored workflows and test helpers still fail closed
      wf_fallback =
        DiffClassifier.classify(
          [".github/workflows/validate.yml"],
          subdir: "apps/engine",
          ignore_fallback_paths: [".github/workflows/infra-cost-watch.yml"]
        )

      assert wf_fallback.full_fallback_reason =~ ".github/workflows/validate.yml"
    end

    test "classifies real git diff via single-pass GitBlobs isolating only the edited config key" do
      dir =
        Path.join(System.tmp_dir!(), "laser_beam_tia_git_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "config"))
      on_exit(fn -> File.rm_rf!(dir) end)

      {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: dir)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir)

      File.write!(Path.join(dir, "config/test.exs"), """
      import Config
      config :grimoire, :full_day_clock, false
      config :grimoire, :work_kind_classifier, model: "clef-flash"
      """)

      {_, 0} = System.cmd("git", ["add", "."], cd: dir)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "base"], cd: dir)

      File.write!(Path.join(dir, "config/test.exs"), """
      import Config
      config :grimoire, :full_day_clock, true
      config :grimoire, :work_kind_classifier, model: "clef-flash"
      """)

      {_, 0} = System.cmd("git", ["add", "."], cd: dir)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "edit one key"], cd: dir)

      blobs =
        GitBlobs.batch_read(
          [{"HEAD~1", "config/test.exs"}, {"HEAD", "config/test.exs"}, {"HEAD", "no/such.ex"}],
          dir
        )

      assert blobs[{"HEAD~1", "config/test.exs"}] =~ "false"
      assert blobs[{"HEAD", "config/test.exs"}] =~ "true"
      assert blobs[{"HEAD", "no/such.ex"}] == ""

      classified =
        DiffClassifier.classify(["config/test.exs"],
          cwd: dir,
          base_ref: "HEAD~1",
          head_ref: "HEAD"
        )

      assert classified.full_fallback_reason == nil
      assert classified.config_keys == ["grimoire:full_day_clock"]
    end

    test "returns fallback on import_config edits, umbrella root files, and custom fallback_paths" do
      dir =
        Path.join(System.tmp_dir!(), "laser_beam_tia_imp_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "config"))
      on_exit(fn -> File.rm_rf!(dir) end)

      {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: dir)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: dir)

      File.write!(Path.join(dir, "config/config.exs"), """
      import Config
      config :grimoire, :quiet_hours, from: ~T[22:00:00]
      config :grimoire, :synth_prompt, :v1
      import_config "\#{config_env()}.exs"
      """)

      {_, 0} = System.cmd("git", ["add", "."], cd: dir)
      {_, 0} = System.cmd("git", ["commit", "-q", "-m", "base"], cd: dir)

      # 1. Editing one key while leaving import_config untouched isolates only that key
      File.write!(Path.join(dir, "config/config.exs"), """
      import Config
      config :grimoire, :quiet_hours, from: ~T[22:00:00]
      config :grimoire, :synth_prompt, :v2
      import_config "\#{config_env()}.exs"
      """)

      narrow =
        DiffClassifier.classify(["config/config.exs"], cwd: dir, base_ref: "HEAD")

      assert narrow.full_fallback_reason == nil
      assert narrow.config_keys == ["grimoire:synth_prompt"]

      # 2. Moving a key across import_config marks that key changed (import epoch changed)
      File.write!(Path.join(dir, "config/config.exs"), """
      import Config
      config :grimoire, :quiet_hours, from: ~T[22:00:00]
      import_config "\#{config_env()}.exs"
      config :grimoire, :synth_prompt, :v1
      """)

      moved =
        DiffClassifier.classify(["config/config.exs"], cwd: dir, base_ref: "HEAD")

      assert moved.full_fallback_reason == nil
      assert moved.config_keys == ["grimoire:synth_prompt"]

      # 3. Editing import_config itself still triggers full fallback
      File.write!(Path.join(dir, "config/config.exs"), """
      import Config
      config :grimoire, :quiet_hours, from: ~T[22:00:00]
      config :grimoire, :synth_prompt, :v1
      import_config "extra.exs"
      import_config "\#{config_env()}.exs"
      """)

      imp_changed =
        DiffClassifier.classify(["config/config.exs"], cwd: dir, base_ref: "HEAD")

      assert imp_changed.full_fallback_reason =~ "import_config changed"

      classified =
        DiffClassifier.classify(["packages/laser_beam_tia/lib/laser_beam_tia/recorder.ex"],
          fallback_paths: ["packages/laser_beam_tia/"]
        )

      assert classified.full_fallback_reason =~ "configured fallback path changed"

      # .formatter.exs does not trigger a full-suite fallback
      fmt = DiffClassifier.classify([".formatter.exs"])
      assert fmt.full_fallback_reason == nil

      umbrella_root = DiffClassifier.classify(["apps/web/mix.exs"])
      assert umbrella_root.full_fallback_reason =~ "repo-wide file changed"

      umbrella_test = DiffClassifier.classify(["apps/web/test/web_live_test.exs"])
      assert umbrella_test.full_fallback_reason == nil
      assert umbrella_test.test_files == ["apps/web/test/web_live_test.exs"]

      custom =
        DiffClassifier.classify(["priv/global_schema.json"],
          fallback_paths: ["priv/global_schema.json"]
        )

      assert custom.full_fallback_reason =~ "configured fallback path changed"
    end

    test "scopes monorepo subdir paths while reading git/working-tree content and honoring repo-root fallbacks" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "laser_beam_tia_subdir_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(dir, "apps/engine/lib/my_app"))
      File.mkdir_p!(Path.join(dir, "apps/web"))
      on_exit(fn -> File.rm_rf!(dir) end)

      File.write!(Path.join(dir, "apps/engine/lib/my_app/billing.ex"), """
      defmodule MyApp.Billing do
        def charge, do: :ok
      end
      """)

      File.write!(Path.join(dir, "apps/web/index.ts"), "export const x = 1;\n")

      # Working-tree classification (head_ref: nil) scoped to apps/engine ignores apps/web
      classified =
        DiffClassifier.classify(
          ["apps/engine/lib/my_app/billing.ex", "apps/web/index.ts"],
          cwd: dir,
          subdir: "apps/engine"
        )

      assert classified.full_fallback_reason == nil
      assert classified.modules == ["MyApp.Billing"]
      assert classified.files == ["lib/my_app/billing.ex"]
      assert classified.changed_files == ["lib/my_app/billing.ex"]

      # Repo-root fallback path still triggers fallback even when outside subdir
      fallback =
        DiffClassifier.classify(
          [".github/workflows/engine-tests.yml", "apps/web/index.ts"],
          cwd: dir,
          subdir: "apps/engine",
          fallback_paths: [".github/workflows/engine-tests.yml"]
        )

      assert fallback.full_fallback_reason =~ ".github/workflows/engine-tests.yml"
    end
  end

  describe "Selector" do
    setup do
      manifest =
        Manifest.new(
          %{
            "findings" => %{
              modules: ["Grimoire.Findings.Http", "Grimoire.Findings.CheckRun"],
              config_keys: ["grimoire:full_day_clock", "grimoire:answering_max_attempts"],
              db_tables: ["check_runs", "findings"],
              files_read: ["priv/checks/map-examples/R01.json", "priv/checks/catalogue"],
              test_files: ["test/grimoire/findings/check_run_wait_test.exs"]
            },
            "models" => %{
              modules: ["Grimoire.Models.Advisor"],
              config_keys: ["grimoire:work_kind_classifier"],
              db_tables: ["models", "public_scores"],
              files_read: ["lib/grimoire/router.ex"],
              test_files: ["test/grimoire/models/advisor_test.exs"]
            }
          },
          compile_dependents: %{
            "Grimoire.Findings.DslMacro" => ["Grimoire.Findings.CheckRun"]
          }
        )

      %{manifest: manifest}
    end

    test "expands macro/compile-time changes through compile_dependents without full fallback", %{
      manifest: manifest
    } do
      sel =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: ["Grimoire.Findings.DslMacro"],
          config_keys: [],
          db_tables: [],
          files: ["lib/grimoire/findings/dsl_macro.ex"],
          test_files: [],
          changed_files: ["lib/grimoire/findings/dsl_macro.ex"]
        })

      assert sel.mode == :selective
      assert sel.selected_units == ["findings"]
      assert sel.skipped_units == ["models"]
      assert sel.expanded_modules == ["Grimoire.Findings.CheckRun"]
      assert sel.reasons_by_unit["findings"] == ["compile_dep:Grimoire.Findings.CheckRun"]
    end

    test "selects only impacted unit on module, config key, table, and directory-file hits", %{
      manifest: manifest
    } do
      sel_tbl =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          config_keys: [],
          db_tables: ["models"],
          files: ["priv/repo/migrations/20261214_alter_models.exs"],
          test_files: [],
          changed_files: ["priv/repo/migrations/20261214_alter_models.exs"]
        })

      assert sel_tbl.selected_units == ["models"]
      assert sel_tbl.skipped_units == ["findings"]

      sel_cfg =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          config_keys: ["grimoire:answering_max_attempts"],
          db_tables: [],
          files: ["config/config.exs"],
          test_files: [],
          changed_files: ["config/config.exs"]
        })

      assert sel_cfg.selected_units == ["findings"]
      assert sel_cfg.skipped_units == ["models"]

      sel_dir =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          config_keys: [],
          db_tables: [],
          files: ["priv/checks/catalogue/checks.tsv"],
          test_files: [],
          changed_files: ["priv/checks/catalogue/checks.tsv"]
        })

      assert sel_dir.selected_units == ["findings"]
      assert sel_dir.reasons_by_unit["findings"] == ["file:priv/checks/catalogue"]
    end

    test "format_markdown reports CAUGHT vs MISSED shadow accuracy against failing units", %{
      manifest: manifest
    } do
      sel =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: ["Grimoire.Findings.Http"],
          config_keys: [],
          db_tables: [],
          files: [],
          test_files: [],
          changed_files: ["lib/grimoire/findings/http.ex"]
        })

      assert Selector.format_markdown(sel, failed_units: ["findings"]) =~ "CAUGHT"
      assert Selector.format_markdown(sel, failed_units: ["models"]) =~ "MISSED"
    end

    test "auto-routes new tests, drops deleted tests, matches wildcard config & .heex templates, and formats files" do
      dir =
        Path.join(System.tmp_dir!(), "laser_beam_tia_sel_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(dir, "test"))
      File.write!(Path.join(dir, "test/live_test.exs"), "")
      File.write!(Path.join(dir, "test/brand_new_test.exs"), "")
      on_exit(fn -> File.rm_rf!(dir) end)

      manifest =
        Manifest.new(%{
          "test/live_test.exs" => %{
            modules: ["MyAppWeb.PageLive"],
            config_keys: ["my_app:*"],
            db_tables: [],
            files_read: ["lib/my_app_web/live/page_live.html.heex"],
            test_files: ["test/live_test.exs"]
          },
          "test/deleted_test.exs" => %{
            modules: ["MyAppWeb.PageLive"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/deleted_test.exs"]
          }
        })

      # 1. .heex template + newly added test + deleted test
      sel =
        Selector.select(
          manifest,
          %{
            full_fallback_reason: nil,
            modules: [],
            config_keys: [],
            db_tables: [],
            files: ["lib/my_app_web/live/page_live.html.heex", "test/brand_new_test.exs"],
            test_files: ["test/brand_new_test.exs", "test/deleted_test.exs"],
            changed_files: [
              "lib/my_app_web/live/page_live.html.heex",
              "test/brand_new_test.exs",
              "test/deleted_test.exs"
            ]
          },
          cwd: dir
        )

      assert sel.mode == :selective
      assert sel.new_test_files == ["test/brand_new_test.exs"]
      assert sel.selected_test_files == ["test/brand_new_test.exs", "test/live_test.exs"]
      assert Selector.format_files(sel) == "test/brand_new_test.exs\ntest/live_test.exs"

      # 2. Wildcard config key `my_app:*` hits on any mapped `my_app:<key>` edit, while
      # an unmapped boot-time key safely falls back even when another test recorded `my_app:*`.
      manifest_with_mapped =
        put_in(manifest, [:units, "test/other_test.exs"], %{
          modules: [],
          functions: [],
          config_keys: ["my_app:known_key"],
          db_tables: [],
          files_read: [],
          test_files: ["test/other_test.exs"],
          duration_ms: nil
        })

      sel_cfg =
        Selector.select(
          manifest_with_mapped,
          %{
            full_fallback_reason: nil,
            modules: [],
            config_keys: ["my_app:known_key"],
            db_tables: [],
            files: ["config/runtime.exs"],
            test_files: [],
            changed_files: ["config/runtime.exs"]
          },
          cwd: dir
        )

      assert sel_cfg.mode == :selective
      assert "test/live_test.exs" in sel_cfg.selected_units
      assert sel_cfg.reasons_by_unit["test/live_test.exs"] == ["config:my_app:*"]

      sel_unmapped =
        Selector.select(
          manifest,
          %{
            full_fallback_reason: nil,
            modules: [],
            config_keys: ["my_app:boot_only_key"],
            db_tables: [],
            files: ["config/runtime.exs"],
            test_files: [],
            changed_files: ["config/runtime.exs"]
          },
          cwd: dir
        )

      assert sel_unmapped.mode == :full_fallback
      assert sel_unmapped.fallback_reason =~ "my_app:boot_only_key"

      # 3. Full fallback emits fallback token in format_files and still surfaces new_test_files
      sel_fb =
        Selector.select(
          manifest,
          %{
            full_fallback_reason: "repo-wide file changed: mix.exs",
            modules: [],
            config_keys: [],
            db_tables: [],
            files: ["mix.exs", "test/brand_new_test.exs"],
            test_files: ["test/brand_new_test.exs"],
            changed_files: ["mix.exs", "test/brand_new_test.exs"]
          },
          cwd: dir
        )

      assert sel_fb.mode == :full_fallback
      assert sel_fb.new_test_files == ["test/brand_new_test.exs"]
      assert Selector.format_files(sel_fb) == "ALL"
    end

    test "format_markdown compacts large per-file manifests cleanly" do
      units =
        for i <- 1..25, into: %{} do
          file = "test/mod_#{i}_test.exs"

          {file,
           %{
             modules: ["MyApp.Mod#{i}"],
             config_keys: [],
             db_tables: [],
             files_read: [],
             test_files: [file]
           }}
        end

      manifest = Manifest.new(units)

      sel =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: ["MyApp.Mod1"],
          config_keys: [],
          db_tables: [],
          files: [],
          test_files: [],
          changed_files: ["lib/my_app/mod_1.ex"]
        })

      md = Selector.format_markdown(sel, failed_units: ["test/mod_1_test.exs"])
      assert md =~ "CAUGHT"
      assert md =~ "test/mod_1_test.exs"
      assert md =~ "Skipped 24 unchanged target(s)."
      refute md =~ "test/mod_25_test.exs"
    end

    test "always_run_tests forces repo-wide ratchet tests to run regardless of diff" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "laser_beam_tia_always_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(dir, "test"))
      File.write!(Path.join(dir, "test/ratchet_test.exs"), "")
      File.write!(Path.join(dir, "test/unmapped_ratchet_test.exs"), "")
      File.write!(Path.join(dir, "test/other_test.exs"), "")
      on_exit(fn -> File.rm_rf!(dir) end)

      manifest =
        Manifest.new(%{
          "test/ratchet_test.exs" => %{
            modules: ["MyApp.Tenancy"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/ratchet_test.exs"]
          },
          "test/other_test.exs" => %{
            modules: ["MyApp.Other"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/other_test.exs"]
          }
        })

      sel =
        Selector.select(
          manifest,
          %{
            full_fallback_reason: nil,
            modules: ["MyApp.Unrelated"],
            config_keys: [],
            db_tables: [],
            files: ["lib/my_app/unrelated.ex"],
            test_files: [],
            changed_files: ["lib/my_app/unrelated.ex"]
          },
          cwd: dir,
          always_run_tests: ["test/ratchet_test.exs", "test/unmapped_ratchet_test.exs"]
        )

      assert sel.mode == :selective
      assert sel.selected_units == ["test/ratchet_test.exs"]
      assert sel.reasons_by_unit["test/ratchet_test.exs"] == ["always_run:test/ratchet_test.exs"]
      assert sel.always_run_tests == ["test/ratchet_test.exs", "test/unmapped_ratchet_test.exs"]

      assert sel.selected_test_files == [
               "test/ratchet_test.exs",
               "test/unmapped_ratchet_test.exs"
             ]

      assert Selector.format_markdown(sel, failed_units: ["test/unmapped_ratchet_test.exs"]) =~
               "CAUGHT"
    end

    test "auto-runs unindexed *_test.exs files on disk added after a stale baseline manifest" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "laser_beam_tia_stale_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(dir, "test/sub"))
      File.write!(Path.join(dir, "test/indexed_test.exs"), "")
      File.write!(Path.join(dir, "test/sub/merged_today_test.exs"), "")
      on_exit(fn -> File.rm_rf!(dir) end)

      manifest =
        Manifest.new(%{
          "test/indexed_test.exs" => %{
            modules: ["MyApp.Indexed"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/indexed_test.exs"]
          }
        })

      sel =
        Selector.select(
          manifest,
          %{
            full_fallback_reason: nil,
            modules: ["MyApp.Unrelated"],
            config_keys: [],
            db_tables: [],
            files: ["lib/my_app/unrelated.ex"],
            test_files: [],
            changed_files: ["lib/my_app/unrelated.ex"]
          },
          cwd: dir
        )

      assert sel.mode == :selective
      assert sel.new_test_files == ["test/sub/merged_today_test.exs"]
      assert sel.selected_test_files == ["test/sub/merged_today_test.exs"]
    end

    test "falls back safely on unmapped boot-time/dependency config keys and counts new tests in Markdown header" do
      manifest =
        Manifest.new(%{
          "test/a_test.exs" => %{
            modules: ["MyApp.A"],
            config_keys: ["my_app:known_key"],
            db_tables: [],
            files_read: [],
            test_files: ["test/a_test.exs"]
          },
          "test/b_test.exs" => %{
            modules: ["MyApp.B"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/b_test.exs"]
          }
        })

      # 1. Unmapped boot-time / dependency config key -> safe full fallback
      sel_unmapped =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          config_keys: ["ash:default_actions_require_atomic?"],
          db_tables: [],
          files: ["config/config.exs"],
          test_files: [],
          changed_files: ["config/config.exs"]
        })

      assert sel_unmapped.mode == :full_fallback

      assert sel_unmapped.fallback_reason =~
               "unmapped config key changed: ash:default_actions_require_atomic?"

      # 2. Brand-new test file with 0 existing hits (PR #321 pattern) -> header & table clearly show 1/3
      sel_new =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          config_keys: [],
          db_tables: [],
          files: ["bin/install-mcp", "test/install_mcp_test.exs"],
          test_files: ["test/install_mcp_test.exs"],
          changed_files: ["bin/install-mcp", "test/install_mcp_test.exs"]
        })

      assert sel_new.mode == :selective
      assert sel_new.selected_test_files == ["test/install_mcp_test.exs"]

      md = Selector.format_markdown(sel_new)
      assert md =~ "`1/3` targets: 0 existing + 1 new, would skip **66.7%**"
      assert md =~ "| `test/install_mcp_test.exs` | Run | new_test |"
    end

    test "FunctionDiff + MFA selection narrows hub-module edits, catches doctests/headers, reports uncovered functions, orders fail-fast, and checks disjoint?/2" do
      base_src = """
      defmodule MyApp.Hub do
        @limit 10

        @doc "iex> MyApp.Hub.alpha(1)\\n2"
        def alpha(x, bump \\\\ 1), do: x + bump

        def beta, do: :ok

        def unused_fn, do: :old
      end
      """

      # 1. Editing only alpha/1..2 body isolates alpha/1 and alpha/2 (NOT beta/0, NOT whole module)
      edited_alpha = String.replace(base_src, "x + bump", "x + bump + 1")

      assert {:ok, %{modules: [], functions: ["MyApp.Hub.alpha/1", "MyApp.Hub.alpha/2"]}} =
               FunctionDiff.diff_sources(base_src, edited_alpha)

      # 2. Editing an `iex>` doctest `@doc` fails closed to whole module (protects `doctest MyApp.Hub`),
      # while editing a plain non-doctest `@doc` narrows strictly to `alpha/1..2`
      edited_doc = String.replace(base_src, "alpha(1)", "alpha(2)")

      assert {:ok, %{modules: ["MyApp.Hub"], functions: []}} =
               FunctionDiff.diff_sources(base_src, edited_doc)

      plain_doc_base = String.replace(base_src, "iex> MyApp.Hub.alpha(1)\\n2", "Adds bump to x.")

      plain_doc_edit =
        String.replace(plain_doc_base, "Adds bump to x.", "Adds bump to x cleanly.")

      assert {:ok, %{modules: [], functions: ["MyApp.Hub.alpha/1", "MyApp.Hub.alpha/2"]}} =
               FunctionDiff.diff_sources(plain_doc_base, plain_doc_edit)

      # 3. Editing module attribute @limit fails closed to whole module
      edited_attr = String.replace(base_src, "@limit 10", "@limit 20")

      assert {:ok, %{modules: ["MyApp.Hub"], functions: []}} =
               FunctionDiff.diff_sources(base_src, edited_attr)

      # 4. Pure # comment edit emits no module/function breakers
      edited_comment = base_src <> "\n# trailing note\n"

      assert {:ok, %{modules: [], functions: []}} =
               FunctionDiff.diff_sources(base_src, edited_comment)

      manifest =
        Manifest.new(%{
          "test/alpha_slow_test.exs" => %{
            modules: ["MyApp.Hub"],
            functions: ["MyApp.Hub.alpha/1"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/alpha_slow_test.exs"],
            duration_ms: 4_500
          },
          "test/alpha_fast_test.exs" => %{
            modules: ["MyApp.Hub"],
            functions: ["MyApp.Hub.alpha/2"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/alpha_fast_test.exs"],
            duration_ms: 120
          },
          "test/beta_test.exs" => %{
            modules: ["MyApp.Hub"],
            functions: ["MyApp.Hub.beta/0"],
            config_keys: [],
            db_tables: [],
            files_read: [],
            test_files: ["test/beta_test.exs"],
            duration_ms: 80
          }
        })

      sel_alpha =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          functions: ["MyApp.Hub.alpha/1", "MyApp.Hub.alpha/2", "MyApp.Hub.unused_fn/0"],
          config_keys: [],
          db_tables: [],
          files: ["lib/my_app/hub.ex"],
          test_files: [],
          changed_files: ["lib/my_app/hub.ex"]
        })

      assert sel_alpha.mode == :selective
      # beta_test.exs is skipped even though it touched MyApp.Hub!
      assert sel_alpha.skipped_units == ["test/beta_test.exs"]
      # Fail-fast ordering puts fastest alpha test first!
      assert sel_alpha.selected_test_files == [
               "test/alpha_fast_test.exs",
               "test/alpha_slow_test.exs"
             ]

      # Untested-Diff X-Ray catches unused_fn/0!
      assert sel_alpha.uncovered_functions == ["MyApp.Hub.unused_fn/0"]
      assert Selector.format_markdown(sel_alpha) =~ "Untested diff"

      sel_beta =
        Selector.select(manifest, %{
          full_fallback_reason: nil,
          modules: [],
          functions: ["MyApp.Hub.beta/0"],
          config_keys: [],
          db_tables: [],
          files: ["lib/my_app/hub.ex"],
          test_files: [],
          changed_files: ["lib/my_app/hub.ex"]
        })

      assert Selector.disjoint?(sel_alpha, sel_beta) == true
      assert Selector.disjoint?(sel_alpha, sel_alpha) == false
    end
  end

  # Records one test file whose helper sets a single `:exclude` tag (`ExUnit.start(exclude: :slow)`
  # style). The file asserts that `:exclude` is a list and holds tests that must stay excluded.
  defp record_with_single_exclude_tag(ex_unit_opts) do
    previous_exclude = Application.fetch_env(:ex_unit, :exclude)

    on_exit(fn ->
      case previous_exclude do
        {:ok, value} -> Application.put_env(:ex_unit, :exclude, value)
        :error -> Application.delete_env(:ex_unit, :exclude)
      end
    end)

    uid = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "laser_beam_tia_exclude_#{uid}")
    test_dir = Path.join(dir, "test")
    File.mkdir_p!(test_dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    helper = Path.join(test_dir, "test_helper.exs")
    File.write!(helper, "ExUnit.configure(exclude: :tia_helper_excluded)\n")

    File.write!(Path.join(test_dir, "exclude_test.exs"), """
    defmodule LaserBeamTiaPerFileExclude#{uid}Test do
      use ExUnit.Case, async: false

      test "sees :exclude as a list" do
        assert :tia_helper_excluded in ExUnit.configuration()[:exclude]
      end

      @tag :tia_helper_excluded
      test "excluded by the helper" do
        flunk("a test excluded by the helper ran")
      end

      @tag :tia_cli_excluded
      test "excluded from the command line" do
        if :tia_cli_excluded in ExUnit.configuration()[:exclude] do
          flunk("a test excluded from the command line ran")
        end
      end
    end
    """)

    PerFile.record_files(["test/exclude_test.exs"],
      apps: [:laser_beam_tia],
      cwd: dir,
      test_helpers: [helper],
      ex_unit_opts: ex_unit_opts
    )
  end
end
