defmodule AshFeatureFlags.Test.InstallerProject do
  @moduledoc """
  Fake host projects for the installer tests, built on `Igniter.Test.test_project/1`.

      AshFeatureFlags.Test.InstallerProject.new(deps: [:ash_postgres], phoenix?: true)
      |> Igniter.compose_task("ash_feature_flags.install", ["--audit"])

  Options:

    * `:deps` - extra dependencies listed in `mix.exs` (atoms), used by data layer detection
    * `:repo?` - add `Test.Repo` (default `true`)
    * `:phoenix?` - add a Phoenix-style router with `:browser` and `:api` pipelines,
      and `Phoenix.PubSub` in the application (default `false`)
    * `:graphql_schema?` - add an Absinthe schema using `AshGraphql` (default `false`)
    * `:json_api_router?` - add a module using `AshJsonApi.Router` (default `false`)
    * `:files` - more files (path => contents)
  """

  @doc "Builds the project; see the module doc for options."
  @spec new(keyword()) :: Igniter.t()
  def new(opts \\ []) do
    Igniter.Test.test_project(files: files(opts))
  end

  @doc "The project files for `new/1`."
  @spec files(keyword()) :: %{String.t() => String.t()}
  def files(opts) do
    deps = [:ash | Keyword.get(opts, :deps, [])] ++ if(opts[:phoenix?], do: [:phoenix], else: [])
    phoenix? = Keyword.get(opts, :phoenix?, false)
    repo? = Keyword.get(opts, :repo?, true)

    children =
      ["TestWeb.Telemetry"] ++
        if(repo?, do: ["Test.Repo"], else: []) ++
        if(phoenix?, do: ["{Phoenix.PubSub, name: Test.PubSub}", "TestWeb.Endpoint"], else: [])

    %{
      ".formatter.exs" => """
      [
        import_deps: [:ash, :ash_postgres, :ash_graphql, :ash_json_api, :absinthe, :phoenix],
        inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
      ]
      """,
      "mix.exs" => """
      defmodule Test.MixProject do
        use Mix.Project

        def project do
          [app: :test, version: "0.1.0", elixir: "~> 1.17", deps: deps()]
        end

        def application do
          [mod: {Test.Application, []}, extra_applications: [:logger]]
        end

        defp deps do
          [
      #{Enum.map_join(deps, ",\n", &"      {#{inspect(&1)}, \">= 0.0.0\"}")}
          ]
        end
      end
      """,
      "lib/test/application.ex" => """
      defmodule Test.Application do
        @moduledoc false
        use Application

        @impl true
        def start(_type, _args) do
          children = [
      #{Enum.map_join(children, ",\n", &"      #{&1}")}
          ]

          opts = [strategy: :one_for_one, name: Test.Supervisor]
          Supervisor.start_link(children, opts)
        end
      end
      """
    }
    |> put_if(repo?, "lib/test/repo.ex", """
    defmodule Test.Repo do
      use AshPostgres.Repo, otp_app: :test
    end
    """)
    |> put_if(phoenix?, "lib/test_web/router.ex", """
    defmodule TestWeb.Router do
      use TestWeb, :router

      pipeline :browser do
        plug :accepts, ["html"]
      end

      pipeline :api do
        plug :accepts, ["json"]
      end

      scope "/", TestWeb do
        pipe_through :browser

        get "/", PageController, :home
      end
    end
    """)
    |> put_if(opts[:graphql_schema?], "lib/test_web/graphql_schema.ex", """
    defmodule TestWeb.GraphqlSchema do
      use Absinthe.Schema

      use AshGraphql,
        domains: [Test.Accounts]

      query do
      end

      subscription do
      end
    end
    """)
    |> put_if(opts[:json_api_router?], "lib/test_web/ash_json_api_router.ex", """
    defmodule TestWeb.AshJsonApiRouter do
      use AshJsonApi.Router,
        domains: [Test.Accounts],
        open_api: "/open_api"
    end
    """)
    |> Map.merge(Keyword.get(opts, :files, %{}))
  end

  defp put_if(map, true, path, contents), do: Map.put(map, path, contents)
  defp put_if(map, _, _path, _contents), do: map
end
