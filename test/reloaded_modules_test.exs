defmodule LaserBeamTia.ReloadedModulesTest do
  use ExUnit.Case, async: false

  alias LaserBeamTia.{Manifest, Recorder, Selector}

  @empty_graph %{
    compile_dependents: %{},
    compile_env_by_module: %{},
    external_resources_by_module: %{}
  }

  setup do
    uid = System.unique_integer([:positive])
    mod = Module.concat(LaserBeamTia, "ReloadFixture#{uid}")
    app = :"laser_beam_tia_reload_fixture_#{uid}"
    dir = Path.join(System.tmp_dir!(), "laser_beam_tia_reload_#{uid}")
    File.mkdir_p!(dir)

    # Mimic needs the abstract code from the `.beam` file, which Mix projects keep by default.
    [{^mod, beam}] =
      with_compiler_option(:debug_info, true, fn ->
        Code.compile_string("""
        defmodule #{inspect(mod)} do
          def total(x), do: helper(x) + 1
          defp helper(x), do: x * 2
        end
        """)
      end)

    File.write!(Path.join(dir, "#{mod}.beam"), beam)
    Code.prepend_path(dir)

    :ok =
      :application.load(
        {:application, app,
         [description: ~c"fixture", vsn: ~c"0", modules: [mod], registered: [], applications: []]}
      )

    on_exit(fn ->
      Enum.each([mod, mimic_original(mod)], &unload/1)
      :application.unload(app)
      Code.delete_path(dir)
      File.rm_rf!(dir)
    end)

    %{app: app, mod: mod, name: inspect(mod)}
  end

  test "function counters follow a Mimic copy and fail closed in the unit where the copy happens",
       %{app: app, mod: mod, name: name} do
    if Recorder.function_counters_supported?() do
      session =
        Recorder.start(
          apps: [app],
          counter_backend: :function_counters,
          compiler_graph: @empty_graph
        )

      try do
        Recorder.reset(session)
        assert mod.total(2) == 5
        before_copy = Recorder.snapshot(session)

        Recorder.reset(session)
        mimic_copy!(mod)
        assert mod.total(2) == 5
        copy_unit = Recorder.snapshot(session)

        Recorder.reset(session)
        idle_unit = Recorder.snapshot(session)

        Recorder.reset(session)
        assert mod.total(2) == 5
        after_copy = Recorder.snapshot(session)

        assert before_copy.functions == ["#{name}.helper/1", "#{name}.total/1"]
        assert before_copy.opaque_modules == []

        assert copy_unit.modules == [name]
        assert copy_unit.opaque_modules == [name]

        assert idle_unit.modules == []

        assert after_copy.functions == ["#{name}.helper/1", "#{name}.total/1"]
        assert after_copy.opaque_modules == []
      after
        Recorder.stop(session)
      end
    end
  end

  test "call counts follow a Mimic copy and fail closed in the unit where the copy happens",
       %{app: app, mod: mod, name: name} do
    session =
      Recorder.start(apps: [app], counter_backend: :call_count, compiler_graph: @empty_graph)

    try do
      Recorder.reset(session)
      mimic_copy!(mod)
      assert mod.total(2) == 5
      copy_unit = Recorder.snapshot(session)

      Recorder.reset(session)
      idle_unit = Recorder.snapshot(session)

      Recorder.reset(session)
      assert mod.total(2) == 5
      after_copy = Recorder.snapshot(session)

      assert copy_unit.modules == [name]
      assert copy_unit.opaque_modules == [name]
      assert idle_unit.modules == []
      assert after_copy.modules == [name]
      assert after_copy.opaque_modules == []
    after
      Recorder.stop(session)
    end
  end

  test "a module deleted and autoloaded mid-unit is opaque, then counted again after reset",
       %{app: app, mod: mod, name: name} do
    if Recorder.function_counters_supported?() do
      session =
        Recorder.start(
          apps: [app],
          counter_backend: :function_counters,
          compiler_graph: @empty_graph
        )

      try do
        Recorder.reset(session)
        # Mimic's after-suite reset deletes copied modules; the next call autoloads the `.beam`
        # file without counters.
        :code.purge(mod)
        :code.delete(mod)
        assert mod.total(2) == 5
        autoloaded_unit = Recorder.snapshot(session)

        Recorder.reset(session)
        assert mod.total(2) == 5
        after_reset = Recorder.snapshot(session)

        assert autoloaded_unit.opaque_modules == [name]
        assert after_reset.functions == ["#{name}.helper/1", "#{name}.total/1"]
        assert after_reset.opaque_modules == []
      after
        Recorder.stop(session)
      end
    end
  end

  test "reset never reloads a module that a mocking library replaced, and records it as opaque",
       %{app: app, mod: mod, name: name} do
    if Recorder.function_counters_supported?() do
      session =
        Recorder.start(
          apps: [app],
          counter_backend: :function_counters,
          compiler_graph: @empty_graph
        )

      try do
        Recorder.reset(session)

        without_module_conflicts(fn ->
          Code.compile_string("defmodule #{name} do\n  def total(_x), do: :mocked\nend")
        end)

        Recorder.reset(session)
        assert mod.total(2) == :mocked
        mocked_unit = Recorder.snapshot(session)

        assert mocked_unit.modules == [name]
        assert mocked_unit.opaque_modules == [name]
      after
        Recorder.stop(session)
      end
    end
  end

  test "records a module that a test only stubs through Mimic", %{app: app, mod: mod, name: name} do
    refute Code.ensure_loaded?(Mimic), "this test defines a stand-in for Mimic's stub/3"
    Code.compile_string("defmodule Mimic do\n  def stub(_module, _fun, _impl), do: :ok\nend")
    on_exit(fn -> unload(Mimic) end)
    mimic = Module.concat(["Mimic"])

    session = Recorder.start(apps: [app], compiler_graph: @empty_graph)

    try do
      Recorder.reset(session)
      assert mimic.stub(mod, :total, fn _ -> 0 end) == :ok
      stub_unit = Recorder.snapshot(session)

      Recorder.reset(session)
      idle_unit = Recorder.snapshot(session)

      assert stub_unit.modules == [name]
      assert stub_unit.functions == []
      assert stub_unit.opaque_modules == []
      assert idle_unit.modules == []
    after
      Recorder.stop(session)
    end
  end

  test "any function change in an opaque module selects the unit; manifests keep opaque modules" do
    copied = %{
      modules: ["MyApp.Calc", "MyApp.Other"],
      functions: ["MyApp.Other.go/0"],
      opaque_modules: ["MyApp.Calc"],
      test_files: ["test/copied_test.exs"]
    }

    precise = %{
      modules: ["MyApp.Calc"],
      functions: ["MyApp.Calc.total/1"],
      test_files: ["test/precise_test.exs"]
    }

    manifest =
      Manifest.new(%{"test/copied_test.exs" => copied, "test/precise_test.exs" => precise})

    sel =
      Selector.select(manifest, %{
        full_fallback_reason: nil,
        modules: [],
        functions: ["MyApp.Calc.helper/1"],
        config_keys: [],
        db_tables: [],
        files: ["lib/my_app/calc.ex"],
        test_files: [],
        changed_files: ["lib/my_app/calc.ex"]
      })

    assert sel.selected_units == ["test/copied_test.exs"]
    assert sel.reasons_by_unit["test/copied_test.exs"] == ["module:MyApp.Calc"]
    assert sel.uncovered_functions == []

    path =
      Path.join(
        System.tmp_dir!(),
        "laser_beam_tia_opaque_#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(path) end)
    Manifest.write!(manifest, path)
    {:ok, read_back} = Manifest.read(path)
    assert read_back.units["test/copied_test.exs"].opaque_modules == ["MyApp.Calc"]
    assert read_back.units["test/precise_test.exs"].opaque_modules == []

    precise_rerun =
      Manifest.new(%{"test/copied_test.exs" => %{copied | opaque_modules: []}})

    merged = Manifest.merge([manifest, precise_rerun])
    assert merged.units["test/copied_test.exs"].opaque_modules == ["MyApp.Calc"]
  end

  # Reproduces what Mimic (1.x and 2.x) does on the first stub of a copied module: recompile the
  # real code as `<Mod>.Mimic.Original.Module`, then replace `Mod` with a proxy that exports
  # `__mimic_info__/0`. Both load while coverage mode is `:none`, as in a real recording run.
  defp mimic_copy!(mod) do
    original = mimic_original(mod)
    {^mod, beam, _file} = :code.get_object_code(mod)

    {:ok, {^mod, [abstract_code: {:raw_abstract_v1, forms}, compile_info: info]}} =
      :beam_lib.chunks(beam, [:abstract_code, :compile_info])

    forms =
      Enum.map(forms, fn
        {:attribute, line, :module, _} -> {:attribute, line, :module, original}
        form -> form
      end)

    options = [:return_errors, :debug_info | Keyword.get(info, :options, []) -- [:from_core]]

    binary =
      case :compile.forms(forms, options) do
        {:ok, ^original, binary} -> binary
        {:ok, ^original, binary, _warnings} -> binary
      end

    {:module, ^original} = :code.load_binary(original, ~c"", binary)

    proxy =
      quote do
        def __mimic_info__, do: :ok
        def total(x), do: unquote(original).total(x)
      end

    without_module_conflicts(fn -> Module.create(mod, proxy, Macro.Env.location(__ENV__)) end)
  end

  defp mimic_original(mod), do: :"#{mod}.Mimic.Original.Module"

  defp without_module_conflicts(fun), do: with_compiler_option(:ignore_module_conflict, true, fun)

  defp with_compiler_option(option, value, fun) do
    previous = Code.get_compiler_option(option)
    Code.put_compiler_option(option, value)

    try do
      fun.()
    after
      Code.put_compiler_option(option, previous)
    end
  end

  defp unload(mod) do
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
  end
end
