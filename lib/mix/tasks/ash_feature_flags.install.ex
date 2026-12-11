if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.AshFeatureFlags.Install do
    @example "mix igniter.install ash_feature_flags --audit --dashboard --propagation pg,phoenix_pubsub"

    @moduledoc """
    Installs ash_feature_flags into a project.

        #{@example}

    or, with the dependency already in `mix.exs`:

        mix ash_feature_flags.install --data-layer postgres --cache ets --audit

    It creates (unless they exist):

      * the domain (`MyApp.FeatureFlags`, registered in `:ash_domains`), or adds to an existing one,
      * the flag resource `MyApp.FeatureFlags.Flag` using `AshFeatureFlags.Resource`
        (and `MyApp.FeatureFlags.FlagAudit` with `--audit`),
      * the instance module `MyApp.Flags` and its config (store, cache, propagation),
      * a child for the instance in the application, after the repo and the PubSub,
      * with `--dashboard`, `--sse`, `--graphql`, `--json-api`, `--typescript`, the
        router, schema and RPC wiring for those front-ends,

    and queues `mix ash.codegen add_feature_flags` for Postgres and SQLite, which
    generates the migrations.

    ## Options

      * `--domain` - the domain module (default `<App>.FeatureFlags`)
      * `--resource` - the flag resource (default `<Domain>.Flag`)
      * `--instance` - the instance module (default `<App>.Flags`)
      * `--repo` - the Ecto repo for SQL data layers (default `<App>.Repo`)
      * `--data-layer` - `postgres`, `sqlite`, `ets` or `mnesia` (default: AshPostgres or
        AshSqlite when the project depends on it, else `ets`)
      * `--cache` - `none`, `ets` (default), `persistent_term`, `redis`, `valkey`, `cachex`,
        `nebulex` or `tiered`
      * `--propagation` - comma separated `pg` (default), `phoenix_pubsub`, `redis`
      * `--audit` - also create the audit log resource
      * `--graphql` - expose the flags through AshGraphql
      * `--json-api` - expose the flags through AshJsonApi
      * `--typescript` - add AshTypescript RPC actions
      * `--dashboard` - mount the LiveView dashboard at `/admin/feature-flags`
      * `--sse` - forward `/feature-flags` (SSE, OFREP, snapshot) to `AshFeatureFlags.Plug`
    """
    @shortdoc "Installs ash_feature_flags: resource, instance, config and optional web wiring"

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :ash,
        example: @example,
        composes: ["ash.codegen"],
        schema: [
          domain: :string,
          resource: :string,
          instance: :string,
          repo: :string,
          data_layer: :string,
          cache: :string,
          propagation: :csv,
          audit: :boolean,
          graphql: :boolean,
          json_api: :boolean,
          typescript: :boolean,
          dashboard: :boolean,
          sse: :boolean,
          yes: :boolean
        ],
        aliases: [d: :domain, r: :resource, y: :yes]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      {igniter, opts} = AshFeatureFlags.Igniter.options(igniter, igniter.args.options)

      if igniter.issues == [] do
        igniter
        |> AshFeatureFlags.Igniter.add_resources(opts)
        |> AshFeatureFlags.Igniter.add_instance(opts)
        |> maybe(opts.graphql?, &AshFeatureFlags.Igniter.add_graphql(&1, opts))
        |> maybe(opts.json_api?, &AshFeatureFlags.Igniter.add_json_api(&1, opts))
        |> maybe(opts.typescript?, &AshFeatureFlags.Igniter.add_typescript(&1, opts))
        |> maybe(opts.dashboard?, &AshFeatureFlags.Igniter.add_dashboard(&1, opts))
        |> maybe(opts.sse?, &AshFeatureFlags.Igniter.add_sse(&1, opts))
      else
        igniter
      end
    end

    defp maybe(igniter, true, fun), do: fun.(igniter)
    defp maybe(igniter, _, _fun), do: igniter
  end
else
  defmodule Mix.Tasks.AshFeatureFlags.Install do
    @moduledoc """
    Installs ash_feature_flags. Requires `igniter`:

        mix igniter.install ash_feature_flags
    """
    @shortdoc "Installs ash_feature_flags (requires igniter)"

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      The task 'ash_feature_flags.install' requires igniter. Add {:igniter, "~> 0.6"} to your
      deps, or follow the manual setup in the installation guide.
      """)

      exit({:shutdown, 1})
    end
  end
end
