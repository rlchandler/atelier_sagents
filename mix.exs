defmodule AtelierSagents.MixProject do
  use Mix.Project

  @version "0.1.0-dev"
  @source_url "https://github.com/rlchandler/atelier_sagents"
  @description "The Sagents runtime adapter: builds an agent from a definition, " <>
                 "runs it, maps its middleware, and captures what it did."

  def project do
    [
      app: :atelier_sagents,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [warnings_as_errors: true],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: @description,
      package: package(),
      docs: docs(),
      name: "Atelier.Sagents",
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  def cli do
    [preferred_envs: [precommit: :test, docs: :dev]]
  end

  # The repo this suite runs against. The rows it runs are `atelier`'s seed,
  # compiled into the dependency. One seed.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp aliases do
    [
      setup: ["deps.get", "ecto.create --quiet -r Atelier.TestRepo"],
      test: [
        "ecto.create --quiet -r Atelier.TestRepo",
        "ecto.migrate --quiet -r Atelier.TestRepo",
        "test"
      ],
      # `format --check-formatted`, not `format`: a check that silently
      # rewrites your files and then passes is not a check, and this alias is
      # what CI runs.
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format --check-formatted",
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
      # What runs agents, without the database: a sandbox with no Repo builds
      # this adapter against the runner alone. The control plane is a test
      # dependency — the seed, the stub tools and the conformance suite are
      # `atelier`'s and stand in for a host's database here.
      sibling(:atelier_runner),
      sibling(:atelier, only: :test),

      # Sagents is a layer on LangChain, so its messages *are* LangChain
      # messages — and the conversion between those and the stored trace format
      # is one thing, not two that have to agree. `atelier_langchain` owns it.
      sibling(:atelier_langchain),
      {:sagents, "~> 0.7.0"},
      langchain(),
      {:postgrex, ">= 0.0.0", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  # LangChain 0.14.4 drops streamed answer text from reasoning models that
  # leave `reasoning_content` off answer chunks, or send it beside the first of
  # them — both of which Grok does. A fork carries the fixes until a release
  # does (brainlid/langchain#651, and one more commit on top). Overridden here
  # as well as in `atelier_langchain`, because Sagents asks for LangChain too,
  # and an override reaches only the packages beneath the one that declares it.
  # Hex publishes no git dependency, so a published build keeps the requirement.
  defp langchain do
    case System.get_env("ATELIER_DEPS") do
      "hex" -> {:langchain, "~> 0.4"}
      _ -> {:langchain, github: "rlchandler/langchain", branch: "atelier-patches", override: true}
    end
  end

  # The packages of this library depend on each other, and they are separate
  # repositories now, so a sibling has to be named rather than inherited.
  #
  # Three forms, one variable:
  #
  #   ATELIER_DEPS=hex    a version requirement — the only form Hex publishes,
  #                       and what `mix hex.publish` has to be run with
  #   ATELIER_DEPS=path   the checkout beside this one, for working on two
  #                       packages at once
  #   unset               git, which is what works before the first release
  #
  # The umbrella could not be published at all: Hex drops a sibling from the
  # tarball with a notice rather than an error, so `atelier` would have shipped
  # without `atelier_spec` and failed at the consumer's compile. That is the
  # problem this split exists to solve, and `ATELIER_DEPS=hex mix hex.build` is
  # what shows it is solved — the sibling appears under the package's
  # dependencies instead of under the excluded list.
  defp sibling(app, opts \\ []) do
    case System.get_env("ATELIER_DEPS") do
      "hex" -> {app, "~> #{@version}", opts}
      "path" -> {app, [path: "../#{app}", override: true] ++ opts}
      _ -> {app, [github: "rlchandler/#{app}", override: true] ++ opts}
    end
  end

  # `override: true` settles the diamond in the path and git forms: `atelier`
  # arrives both directly and through `atelier_langchain`. A Hex requirement
  # needs no override — two requirements for one package is what the resolver
  # is for.

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib mix.exs README.md LICENSE)
    ]
  end

  # Two names: the adapter a host configures, and the observability hook it
  # installs. Neither is called by hand.
  defp docs do
    groups = groups_for_modules()
    published = Enum.flat_map(groups, fn {_group, modules} -> modules end)

    [
      main: "readme",
      extras: ["README.md"],
      output: if(internal_docs?(), do: "doc/internal", else: "doc"),
      filter_modules: fn module, _metadata -> internal_docs?() or module in published end,
      groups_for_modules: groups
    ]
  end

  @doc false
  def groups_for_modules,
    do: [{"Installing it", [Atelier.Runtime.Sagents, Atelier.Runtime.Sagents.Observability]}]

  defp internal_docs?, do: System.get_env("ATELIER_INTERNAL_DOCS") == "1"
end
