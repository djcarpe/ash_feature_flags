if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.AshFeatureFlags.Gen.Resource do
    @example "mix ash_feature_flags.gen.resource MyApp.Billing.Flag --domain MyApp.Billing --audit"

    @moduledoc """
    Generates a feature flag resource (and optionally its audit resource) in a
    domain, without the instance, config or web wiring that
    `mix ash_feature_flags.install` adds. Useful for a second flag store, e.g.
    one per bounded context.

        #{@example}

    ## Options

      * `--domain` - the domain to add the resource to (default: the resource's parent
        module, e.g. `MyApp.Billing` for `MyApp.Billing.Flag`); created if missing
      * `--repo` - the Ecto repo for SQL data layers (default `<App>.Repo`)
      * `--data-layer` - `postgres`, `sqlite`, `ets` or `mnesia` (default: detected from deps)
      * `--audit` - also create `<Resource>Audit`

    Queues `mix ash.codegen add_feature_flags` for SQL data layers.
    """
    @shortdoc "Generates a feature flag resource"

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :ash,
        example: @example,
        positional: [:resource],
        composes: ["ash.codegen"],
        schema: [
          domain: :string,
          repo: :string,
          data_layer: :string,
          audit: :boolean,
          yes: :boolean
        ],
        aliases: [d: :domain, y: :yes]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      resource = Igniter.Project.Module.parse(igniter.args.positional.resource)
      options = igniter.args.options

      domain =
        options[:domain] ||
          resource
          |> Module.split()
          |> Enum.drop(-1)
          |> case do
            [] -> nil
            parts -> Module.concat(parts)
          end

      {igniter, opts} =
        AshFeatureFlags.Igniter.options(
          igniter,
          Keyword.merge(options, resource: resource, domain: domain)
        )

      if igniter.issues == [] do
        AshFeatureFlags.Igniter.add_resources(igniter, opts)
      else
        igniter
      end
    end
  end
else
  defmodule Mix.Tasks.AshFeatureFlags.Gen.Resource do
    @moduledoc "Generates a feature flag resource. Requires `igniter`."
    @shortdoc "Generates a feature flag resource (requires igniter)"

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("The task 'ash_feature_flags.gen.resource' requires igniter.")
      exit({:shutdown, 1})
    end
  end
end
