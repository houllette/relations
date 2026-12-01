defmodule Relations.MixProject do
  use Mix.Project

  @source_url "https://github.com/houllette/relations"

  def project do
    [
      app: :relations,
      version: "0.1.0-dev",
      elixir: "~> 1.20",
      description: "Reusable graph recipes for Elixir applications using Relate",
      source_url: @source_url,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url},
        files: ~w(lib examples mix.exs README.md LICENSE .formatter.exs)
      ],
      docs: [main: "readme", extras: ["README.md"]],
      deps: deps(),
      aliases: aliases(),
      dialyzer: [plt_file: {:no_warn, "priv/plts/dialyzer.plt"}, plt_add_apps: [:ex_unit, :mix]],
      usage_rules: [file: "AGENTS.md", usage_rules: {:all, link: :markdown}]
    ]
  end

  def cli, do: [preferred_envs: [precommit: :test]]

  defp deps do
    [
      {:relatex, "~> 0.2.0"},
      {:tidewave, "~> 0.8", only: :dev},
      {:bandit, "~> 1.0", only: :dev},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.2", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      tidewave:
        "run -e '{:ok, _} = Bandit.start_link(plug: Tidewave, ip: {127, 0, 0, 1}, port: 4028); Process.sleep(:infinity)'",
      precommit: [
        "deps.unlock --check-unused",
        "hex.audit",
        "deps.audit",
        "compile --warnings-as-errors",
        "format",
        "credo --strict",
        "usage_rules.sync --yes",
        "xref graph --label compile-connected --fail-above 0",
        "docs --warnings-as-errors",
        "test --warnings-as-errors"
      ]
    ]
  end
end
