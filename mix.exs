defmodule Countersign.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/mkreyman/countersign"

  def project do
    [
      app: :countersign,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: "Self-hosted e-signatures for Phoenix: no DocuSign, no per-envelope fees.",
      package: package(),
      docs: docs(),
      name: "Countersign",
      source_url: @source_url,
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts"
      ]
    ]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.12"},
      {:oban, "~> 2.19"},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:plug, "~> 1.16"},
      {:bcrypt_elixir, "~> 3.2"},
      {:jason, "~> 1.4"},
      {:x509, "~> 0.9"},
      {:postgrex, "~> 0.20", only: [:dev, :test]},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      precommit: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "test"
      ]
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"},
      files: ~w(lib guides .formatter.exs mix.exs README.md LICENSE NOTICE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "guides/getting-started.md",
        "guides/host.md",
        "guides/signable.md",
        "guides/delivery.md",
        "guides/security.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "SECURITY.md"
      ],
      groups_for_extras: [
        Guides: ~r{guides/}
      ],
      groups_for_modules: [
        Behaviours: [Countersign.Host, Countersign.Signable, Countersign.Delivery],
        Core: [
          Countersign.Config,
          Countersign.Requests,
          Countersign.Request,
          Countersign.Code,
          Countersign.Disclosure,
          Countersign.Migrations,
          Countersign.Sweep,
          Countersign.Certificate,
          Countersign.Certificate.HTML
        ],
        Web: [
          Countersign.Router,
          Countersign.Web.Admit,
          Countersign.Web.LinkController,
          Countersign.Web.LinkHTML,
          Countersign.Web.DocumentController,
          Countersign.Web.SigningLive
        ],
        Workers: [
          Countersign.Workers.Delivery,
          Countersign.Workers.Daily,
          Countersign.Workers.Certificate,
          Countersign.Workers.Code
        ],
        Seal: [Countersign.Seal, Countersign.Seal.Cert],
        Internals: [Countersign.Token, Countersign.Hint, Countersign.Crypto]
      ]
    ]
  end
end
