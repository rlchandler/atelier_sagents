defmodule AtelierSagents.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @description "The Sagents runtime adapter: builds an agent from a definition, " <>
                 "runs it, maps its middleware, and captures what it did."

  def project do
    [
      app: :atelier_sagents,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [warnings_as_errors: true],
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: @description,
      package: package(),
      name: "Atelier.Sagents"
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  # The rows this adapter is tested against are `atelier`'s, compiled into its
  # own build in the test environment. One seed, from the dependency.
  defp elixirc_paths(:test), do: ["lib"]
  defp elixirc_paths(_env), do: ["lib"]

  defp aliases do
    [
      test: [
        "ecto.create --quiet -r Atelier.TestRepo",
        "ecto.migrate --quiet -r Atelier.TestRepo",
        "test"
      ]
    ]
  end

  # The two frameworks are required here rather than optional, because this
  # package is the adapter: a build of it without them would be a package that
  # cannot do the one thing it is for. A host that wants another framework
  # depends on that adapter instead, and neither reaches `atelier`.
  defp deps do
    [
      {:atelier, in_umbrella: true},

      # Sagents is a layer on LangChain, so its messages *are* LangChain
      # messages — and the conversion between those and the stored trace format
      # is one thing, not two that have to agree. `atelier_langchain` owns it.
      {:atelier_langchain, in_umbrella: true},
      {:sagents, "~> 0.7.0"},
      {:langchain, "~> 0.4"},
      {:postgrex, ">= 0.0.0", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => "https://github.com/example/atelier"},
      files: ~w(lib mix.exs LICENSE)
    ]
  end
end
