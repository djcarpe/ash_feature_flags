if Code.ensure_loaded?(OpenFeature.Client) do
  defmodule AshFeatureFlags.Store.OpenFeature do
    @schema [
      instance: [type: :atom, default: nil, doc: false],
      domain: [
        type: :string,
        default: "default",
        doc: "The OpenFeature domain whose provider evaluates the flags."
      ],
      flags: [
        type: :any,
        required: true,
        doc: """
        The flags to evaluate, since OpenFeature has no "evaluate everything" call.
        A map or keyword list of `key => type` or `key => {type, default}`, where
        type is `:boolean`, `:string`, `:number` or `:map`; or a list of keys
        (boolean flags).
        """
      ],
      include_actor: [
        type: :boolean,
        default: true,
        doc:
          "Pass the actor in the OpenFeature context under `\"actor\"` (useful for Elixir providers; drop it for providers that serialize the context)."
      ],
      tenant_attribute: [
        type: :string,
        default: "tenant",
        doc: "Context attribute that carries the tenant."
      ],
      poll_interval: [
        type: {:or, [:pos_integer, {:in, [nil]}]},
        default: nil,
        doc:
          "Also poll (evaluate with `poll_context`) every N ms, for providers that emit no events."
      ],
      poll_context: [type: :any, default: [], doc: "Evaluation context for the poller."]
    ]

    @moduledoc """
    A store that evaluates through any provider registered with the
    OpenFeature Elixir SDK, so SDK-based providers (flagd, GO Feature Flag,
    an in-house provider, LaunchDarkly's or ConfigCat's when they ship one, or
    another app's `AshFeatureFlags.OpenFeature.Provider`) feed an instance with
    its cache, subscriptions, propagation and front-end transports.

        OpenFeature.set_provider("flags", MyProvider.new(...))

        use AshFeatureFlags,
          otp_app: :my_app,
          store: {AshFeatureFlags.Store.OpenFeature,
                  domain: "flags",
                  flags: %{"new_checkout" => :boolean, "checkout_theme" => {:string, "classic"}}}

    Each listed flag is resolved with `OpenFeature.Client.get_<type>_details/4`
    using a client of `domain`, fetched on every call so a provider swapped with
    `OpenFeature.set_provider/2` is used immediately. The context passed is
    `%{"targetingKey" => ..., "tenant" => ..., "actor" => actor, ...attributes}`.
    OpenFeature reasons, variants and flag metadata are kept; error codes map
    to evaluation errors (`:flag_not_found`, `:type_mismatch`, everything else
    `:provider_error`).

    Change detection: the store registers an `OpenFeature.EventEmitter`
    handler for the domain's `:configuration_changed` events. Events whose
    details list changed flags (`flags_changed` or `flagsChanged`) publish one
    `:updated` event per key, others publish `:refreshed`. For providers that
    emit nothing, set `poll_interval:` to use `AshFeatureFlags.Store.Poller`.

    Options:

    #{Spark.Options.docs(Keyword.delete(@schema, :instance))}

    Documentation:

    * https://hexdocs.pm/open_feature/0.1.3 (Elixir SDK: providers, clients, events)
    * https://openfeature.dev/specification/sections/events (provider events and `flagsChanged`)
    """

    @behaviour AshFeatureFlags.Store

    alias AshFeatureFlags.{Context, Evaluation}
    alias OpenFeature.Client

    @types [:boolean, :string, :number, :map]

    @impl true
    def init(opts) do
      with {:ok, validated} <- Spark.Options.validate(opts, @schema),
           config = Map.new(validated),
           {:ok, flags} <- normalize_flags(config.flags) do
        {:ok, %{config | flags: flags}}
      end
    end

    defp normalize_flags(flags) when is_map(flags) or is_list(flags) do
      flags
      |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
        case normalize_flag(entry) do
          {:ok, flag} ->
            {:cont, {:ok, [flag | acc]}}

          :error ->
            {:halt,
             {:error, ArgumentError.exception("invalid OpenFeature flag spec: #{inspect(entry)}")}}
        end
      end)
      |> case do
        {:ok, []} -> {:error, ArgumentError.exception(":flags must list at least one flag")}
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end

    defp normalize_flags(other),
      do: {:error, ArgumentError.exception("invalid :flags #{inspect(other)}")}

    defp normalize_flag({key, type}) when type in @types,
      do: {:ok, {to_string(key), type, default(type)}}

    defp normalize_flag({key, {type, default}}) when type in @types do
      if valid_default?(type, default), do: {:ok, {to_string(key), type, default}}, else: :error
    end

    defp normalize_flag(key) when is_binary(key) or is_atom(key),
      do: {:ok, {to_string(key), :boolean, false}}

    defp normalize_flag(_), do: :error

    defp default(:boolean), do: false
    defp default(:string), do: ""
    defp default(:number), do: 0
    defp default(:map), do: %{}

    defp valid_default?(:boolean, v), do: is_boolean(v)
    defp valid_default?(:string, v), do: is_binary(v)
    defp valid_default?(:number, v), do: is_number(v)
    defp valid_default?(:map, v), do: is_map(v)

    @impl true
    def capabilities(_config), do: [:remote_evaluation, :list, :watch]

    @impl true
    def children(config, instance) do
      watcher = [
        %{
          id: {__MODULE__.Watcher, config.domain},
          start: {__MODULE__.Watcher, :start_link, [[instance: instance, domain: config.domain]]}
        }
      ]

      poller =
        case config.poll_interval do
          nil ->
            []

          interval ->
            ctx = Context.new(config.poll_context)

            fetch = fn meta ->
              case evaluate_all(config, ctx) do
                {:ok, evaluations} ->
                  {:ok, AshFeatureFlags.Store.Poller.fingerprints(evaluations), meta}

                {:error, error} ->
                  {:error, error, meta}
              end
            end

            [
              {AshFeatureFlags.Store.Poller,
               instance: instance,
               interval: interval,
               source: :open_feature,
               tenant: ctx.tenant,
               fetch: fetch}
            ]
        end

      watcher ++ poller
    end

    @impl true
    def evaluate_all(config, %Context{} = ctx) do
      client = OpenFeature.get_client(config.domain)
      of_context = of_context(config, ctx)

      {:ok,
       Map.new(config.flags, fn {key, type, default} ->
         {key, resolve(client, key, type, default, of_context)}
       end)}
    rescue
      exception -> {:error, exception}
    end

    @impl true
    def list_flags(config, ctx) do
      with {:ok, evaluations} <- evaluate_all(config, ctx) do
        {:ok, AshFeatureFlags.Store.HTTP.flags_from_evaluations(evaluations, :open_feature)}
      end
    end

    @doc """
    The OpenFeature evaluation context for an `AshFeatureFlags.Context`.

        iex> config = %{include_actor: true, tenant_attribute: "tenant"}
        iex> ctx = AshFeatureFlags.Context.new(targeting_key: "u1", tenant: "acme", attributes: %{"plan" => "pro"})
        iex> AshFeatureFlags.Store.OpenFeature.of_context(config, ctx)
        %{"targetingKey" => "u1", "tenant" => "acme", "plan" => "pro"}
    """
    @spec of_context(map(), Context.t()) :: map()
    def of_context(config, %Context{} = ctx) do
      ctx.attributes
      |> maybe_put("targetingKey", ctx.targeting_key)
      |> maybe_put(config.tenant_attribute, ctx.tenant)
      |> maybe_put("actor", if(config.include_actor, do: ctx.actor))
    end

    defp maybe_put(map, _key, nil), do: map
    defp maybe_put(map, key, value), do: Map.put(map, key, value)

    defp resolve(client, key, type, default, of_context) do
      details =
        case type do
          :boolean -> Client.get_boolean_details(client, key, default, context: of_context)
          :string -> Client.get_string_details(client, key, default, context: of_context)
          :number -> Client.get_number_details(client, key, default, context: of_context)
          :map -> Client.get_map_details(client, key, default, context: of_context)
        end

      to_evaluation(key, details)
    end

    defp to_evaluation(key, %{error_code: nil} = details) do
      %Evaluation{
        key: key,
        value: details.value,
        variant: details.variant,
        reason: reason(details.reason),
        version: version(details.flag_metadata),
        metadata: %{"provider" => "open_feature", "flag_metadata" => details.flag_metadata || %{}}
      }
    end

    defp to_evaluation(key, %{error_code: code} = details) do
      error =
        case code do
          :flag_not_found -> :flag_not_found
          :type_mismatch -> :type_mismatch
          _ -> :provider_error
        end

      %{
        Evaluation.error(key, error, details.error_message || to_string(code))
        | metadata: %{"provider" => "open_feature", "error_code" => to_string(code)}
      }
    end

    defp reason(reason)
         when reason in [
                :static,
                :default,
                :targeting_match,
                :split,
                :cached,
                :disabled,
                :error,
                :unknown
              ],
         do: reason

    defp reason(:stale), do: :cached
    defp reason(_), do: :unknown

    defp version(%{"version" => v}) when is_integer(v), do: v
    defp version(_), do: nil

    defmodule Watcher do
      @moduledoc false
      # Turns OpenFeature :configuration_changed events of a domain into
      # instance change events. The handler only forwards a message, so no
      # work happens inside OpenFeature's event emitter.
      use GenServer

      alias AshFeatureFlags.{Event, Instance}

      def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

      @impl true
      def init(opts) do
        Process.flag(:trap_exit, true)
        pid = self()
        handler = fn details -> send(pid, {:configuration_changed, details}) end
        OpenFeature.EventEmitter.add_handler(opts.domain, :configuration_changed, handler)
        {:ok, Map.put(opts, :handler, handler)}
      end

      @impl true
      def handle_info({:configuration_changed, details}, state) do
        changed =
          Map.get(details, :flags_changed) || Map.get(details, "flags_changed") ||
            Map.get(details, :flagsChanged) || Map.get(details, "flagsChanged")

        case changed do
          [_ | _] = keys ->
            for key <- Enum.uniq(keys) do
              Instance.publish(
                state.instance,
                Event.new(state.instance, :updated, key: to_string(key))
              )
            end

          _ ->
            Instance.publish(state.instance, Event.new(state.instance, :refreshed))
        end

        {:noreply, state}
      end

      def handle_info(_, state), do: {:noreply, state}

      @impl true
      def terminate(_reason, state) do
        OpenFeature.EventEmitter.remove_handler(
          state.domain,
          :configuration_changed,
          state.handler
        )
      catch
        :exit, _ -> :ok
      end
    end
  end
end
