defmodule LaserBeamTia.MixProject do
  use Mix.Project

  @version "0.3.10"
  @source_url "https://github.com/Trellys-LLC/laser_beam_tia"

  def project do
    [
      app: :laser_beam_tia,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: false,
      description:
        "BEAM-native Test Impact Analysis for ExUnit: combines OTP 27+ JIT function counters, " <>
          "Mix compile-time/macro/compile_env graphs, AST config-key & migration-table diffing, " <>
          "Ecto/Postgrex SQL tracking, and runtime file tracing with zero runtime dependencies.",
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: docs(),
      dialyzer: [plt_add_apps: [:mix, :ex_unit]],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.37", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      groups_for_modules: [
        "Core API": [
          LaserBeamTia,
          LaserBeamTia.Recorder,
          LaserBeamTia.Manifest,
          LaserBeamTia.CompilerGraph,
          LaserBeamTia.DiffClassifier,
          LaserBeamTia.FunctionDiff,
          LaserBeamTia.Selector
        ],
        "ExUnit Integration": [
          LaserBeamTia.ExUnit,
          LaserBeamTia.PerFile,
          LaserBeamTia.FailureFormatter
        ],
        "Mix Tasks": [
          Mix.Tasks.Test.Tia,
          Mix.Tasks.LaserBeamTia.Init,
          Mix.Tasks.LaserBeamTia.Record,
          Mix.Tasks.LaserBeamTia.Merge,
          Mix.Tasks.LaserBeamTia.Select
        ],
        Utilities: [
          LaserBeamTia.GitBlobs
        ]
      ]
    ]
  end
end
