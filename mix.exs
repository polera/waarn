defmodule Waarn.MixProject do
  use Mix.Project

  def project do
    [
      app: :waarn,
      version: "0.1.0",
      elixir: "~> 1.17",
      archives: [hex: ">= 2.6.0"],
      hex: [cooldown: "7d"],
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [
      mod: {Waarn.Application, []},
      extra_applications: [:logger, :runtime_tools, :inets, :xmerl],
      included_applications: [:aws_credentials]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix, "~> 1.7"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_view, "~> 1.0"},
      {:bandit, "~> 1.6"},
      {:jason, "~> 1.4"},
      {:open_api_spex, "~> 3.21"},
      {:req, "~> 0.5"},
      {:goth, "~> 1.4"},
      {:aws_credentials, "~> 1.1"},
      {:aws_signature, "~> 0.4"},
      {:ecto_sql, "~> 3.12"},
      {:postgrex, ">= 0.0.0"},
      {:ayesql, "~> 1.1"},
      {:redix, "~> 1.5"},
      {:libcluster, "~> 3.5"},
      {:yaml_elixir, "~> 2.13"},
      {:protobuf, "~> 0.17"},
      {:brod, "~> 4.7"},
      {:telemetry_metrics, "~> 1.1"},
      {:telemetry_metrics_prometheus_core, "~> 1.2"},
      {:bypass, "~> 2.1", only: :test},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"]
    ]
  end
end
