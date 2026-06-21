defmodule OrangePiZero3W.MixProject do
  use Mix.Project

  @app :orangepi_zero3w
  @version "0.1.0"
  @github_url "https://github.com/haruno-haru/orangepi_zero3w"

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: dialyzer(),
      source_url: @github_url,
      homepage_url: @github_url,
      description: description(),
      package: package(),
      docs: docs()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.34", only: [:dev, :docs], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp dialyzer do
    [
      flags: [:extra_return, :missing_return, :error_handling, :unknown],
      plt_add_apps: [:mix]
    ]
  end

  defp description do
    "Board companion library for Orange Pi Zero 3W (Allwinner A733) on Linux and Nerves."
  end

  defp package do
    [
      name: to_string(@app),
      files: ~w(
        lib
        .formatter.exs
        mix.exs
        README.md
        LICENSE
      ),
      licenses: ["MIT"],
      links: %{"GitHub" => @github_url}
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url_pattern: "#{@github_url}/blob/v#{@version}/%{path}#L%{line}",
      extras: ["README.md", "LICENSE"],
      groups_for_modules: [
        "Board & Supervision": [
          OrangePiZero3W,
          OrangePiZero3W.Board,
          OrangePiZero3W.Bluetooth
        ],
        "Display & HDR": [
          OrangePiZero3W.HDRProfile
        ],
        "Telemetry & Hardware Controls": [
          OrangePiZero3W.Thermal,
          OrangePiZero3W.Thermal.Zone,
          OrangePiZero3W.Thermal.CoolingDevice,
          OrangePiZero3W.Fan,
          OrangePiZero3W.CPU,
          OrangePiZero3W.CPU.Cluster,
          OrangePiZero3W.LED,
          OrangePiZero3W.Power
        ]
      ]
    ]
  end
end
