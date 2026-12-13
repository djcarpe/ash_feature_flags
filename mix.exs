defmodule AshFeatureFlags.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/djcarpe/ash_feature_flags"

  def project do
    [
      app: :ash_feature_flags,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      consolidate_protocols: Mix.env() != :test,
      deps: deps(),
      aliases: aliases(),
      package: package(),
      docs: docs(),
      description:
        "Feature flags for the Ash Framework: any Ash data layer or major flag provider, " <>
          "cluster-wide propagation, GraphQL/JSON:API/TypeScript reactivity, caching and a LiveView admin.",
      source_url: @source_url,
      test_coverage: [summary: [threshold: 0]],
      dialyzer: [plt_add_apps: [:mix, :ex_unit]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {AshFeatureFlags.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Every integration is optional: the library compiles the adapter for a backend
  # only when that backend's package is in the host application.
  @hex_deps [
    {:ash, "~> 3.40"},
    {:spark, "~> 2.7"},
    {:jason, "~> 1.4"},
    {:telemetry, "~> 1.2"},

    # Data layers (the host app picks one; migrations come from `mix ash.codegen`)
    {:ash_postgres, "~> 2.6", optional: true},
    {:ash_sqlite, "~> 0.2", optional: true},

    # API layers for non-Elixir front-ends
    {:ash_graphql, "~> 1.8", optional: true},
    {:absinthe, "~> 1.7", optional: true},
    {:absinthe_plug, "~> 1.5", optional: true},
    {:absinthe_phoenix, "~> 2.0", optional: true},
    {:ash_json_api, "~> 1.4", optional: true},
    {:ash_typescript, "~> 0.20", optional: true},

    # Phoenix, LiveView, channels and SSE
    {:plug, "~> 1.16", optional: true},
    {:phoenix, "~> 1.7", optional: true},
    {:phoenix_pubsub, "~> 2.1", optional: true},
    {:phoenix_html, "~> 4.1", optional: true},
    {:phoenix_live_view, "~> 1.0", optional: true},
    {:ash_phoenix, "~> 2.1", optional: true},

    # Cache and propagation backends
    {:redix, "~> 1.5", optional: true},
    {:cachex, "~> 4.0", optional: true},
    {:nebulex, "~> 3.0", optional: true},

    # Remote providers and OpenFeature
    {:req, "~> 0.5", optional: true},
    {:open_feature, "~> 0.1", optional: true},

    # Installer
    {:igniter, "~> 0.6", optional: true},

    # Test-only
    {:simple_sat, "~> 0.1 and >= 0.1.1", only: :test},
    {:stream_data, "~> 1.1", only: [:dev, :test]},
    {:lazy_html, ">= 0.1.0", only: :test},
    {:bandit, "~> 1.5", only: :test},
    {:ex_doc, "~> 0.34", only: :dev, runtime: false}
  ]

  # When the Hex registry is unreachable (air-gapped builds) a git-ignored
  # `local_deps.exs` can map every package to a local checkout. It returns a
  # keyword list of `name: "/path/to/checkout"`.
  defp deps do
    case File.exists?(Path.join(__DIR__, "local_deps.exs")) do
      false ->
        @hex_deps

      true ->
        {local, _} = Code.eval_file(Path.join(__DIR__, "local_deps.exs"))
        local = Map.new(local)

        direct =
          @hex_deps
          |> Enum.map(fn
            {name, req} -> {name, req, []}
            other -> other
          end)
          |> Enum.filter(fn {name, _, _} -> Map.has_key?(local, name) end)
          |> Enum.map(fn {name, _req, opts} ->
            {name, [path: local[name], override: true] ++ Keyword.take(opts, [:only, :runtime])}
          end)

        direct_names = Enum.map(direct, &elem(&1, 0))

        transitive =
          local
          |> Enum.reject(fn {name, _} -> name in direct_names end)
          |> Enum.map(fn {name, path} -> {name, path: path, override: true} end)

        direct ++ transitive
    end
  end

  defp aliases do
    [
      "test.reset": ["ash_postgres.drop", "ash_postgres.create", "ash_postgres.migrate"]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files:
        ~w(lib priv/static .formatter.exs mix.exs README.md CHANGELOG.md LICENSE documentation)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: [
        "README.md",
        "documentation/installation.md",
        "documentation/frontend.md",
        "documentation/graphql.md",
        "documentation/json_api.md",
        "documentation/dashboard.md",
        "documentation/design.md",
        "CHANGELOG.md"
      ],
      groups_for_extras: [
        Guides: ~r/documentation\/(?!design)/,
        Reference: ["documentation/design.md", "CHANGELOG.md"]
      ]
    ]
  end
end
