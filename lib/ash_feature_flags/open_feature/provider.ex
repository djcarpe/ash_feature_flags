if Code.ensure_loaded?(OpenFeature.Provider) do
  defmodule AshFeatureFlags.OpenFeature.Provider do
    @moduledoc """
    An OpenFeature provider backed by an `AshFeatureFlags` instance, so code
    that uses the OpenFeature Elixir SDK (`open_feature`) resolves flags from
    your Ash resource, a hosted provider store or any other store.

        # application start, after MyApp.Flags is started
        {:ok, _} = OpenFeature.set_provider(AshFeatureFlags.OpenFeature.Provider.new(MyApp.Flags))

        client = OpenFeature.get_client()
        OpenFeature.Client.get_boolean_value(client, "new_checkout", false, context: %{"targetingKey" => "user-1"})
        OpenFeature.Client.get_string_details(client, "checkout_theme", "classic",
          context: %{"targetingKey" => "user-1", "tenant" => "acme", "actor" => current_user, "plan" => "pro"})

    Context mapping: `"targetingKey"` (or `"targeting_key"`) is the targeting
    key, `"tenant"` the tenant, `"actor"` the actor (any term, so Ash policies
    and `actor.*` rule conditions work), and every other entry an attribute.

    Results: our evaluation reasons are OpenFeature reasons already
    (`:static`, `:default`, `:targeting_match`, `:split`, `:disabled`,
    `:cached`, `:error`). Unknown flags resolve to `{:error, :flag_not_found}`
    (the SDK serves the default with `error_code: :flag_not_found`); values of
    the wrong type resolve to the default with `error_code: :type_mismatch`;
    store failures resolve to the default with `error_code: :general`. The
    flag version and rule id are returned as flag metadata.

    Events: `initialize/3` starts a small listener under the instance's
    supervisor that subscribes to the instance and emits
    `:configuration_changed` through `OpenFeature.EventEmitter` for every change
    (details: `%{provider: name, flags_changed: [key], message: type}`, with
    `flags_changed: []` for `:refreshed`), so handlers added with
    `OpenFeature.Client.add_event_handler(client, :configuration_changed, fun)`
    run when a flag changes anywhere in the cluster. `shutdown/1` stops it. If
    the instance restarts, call `OpenFeature.set_provider/2` again.
    """

    @behaviour OpenFeature.Provider

    alias AshFeatureFlags.{Context, Evaluation, Instance}
    alias OpenFeature.ResolutionDetails

    defstruct name: "AshFeatureFlags", instance: nil, domain: nil, state: :not_ready, hooks: []

    @type t :: %__MODULE__{
            name: String.t(),
            instance: module(),
            domain: String.t() | nil,
            state: atom(),
            hooks: list()
          }

    @doc """
    Builds a provider for `instance`. Options: `:name` (default
    `"AshFeatureFlags(MyApp.Flags)"`; the SDK compares providers by module and
    name, so names must differ between instances) and `:hooks`.
    """
    @spec new(module(), keyword()) :: t()
    def new(instance, opts \\ []) do
      %__MODULE__{
        instance: instance,
        name: Keyword.get(opts, :name, "AshFeatureFlags(#{inspect(instance)})"),
        hooks: Keyword.get(opts, :hooks, [])
      }
    end

    @impl true
    def initialize(%__MODULE__{instance: instance} = provider, domain, _context) do
      if Instance.runtime(instance) == nil do
        {:error, :provider_fatal}
      else
        spec = %{
          id: listener_id(domain),
          start:
            {__MODULE__.Listener, :start_link,
             [[instance: instance, domain: domain, name: provider.name]]},
          restart: :transient
        }

        _ = stop_listener(instance, domain)

        case Supervisor.start_child(instance, spec) do
          {:ok, _pid} -> {:ok, %{provider | domain: domain, state: :ready}}
          {:error, reason} -> {:error, reason}
        end
      end
    end

    @impl true
    def shutdown(%__MODULE__{instance: instance, domain: domain}) do
      stop_listener(instance, domain)
      :ok
    end

    defp listener_id(domain), do: {__MODULE__.Listener, domain}

    defp stop_listener(instance, domain) do
      _ = Supervisor.terminate_child(instance, listener_id(domain))
      _ = Supervisor.delete_child(instance, listener_id(domain))
      :ok
    catch
      :exit, _ -> :ok
    end

    @impl true
    def resolve_boolean_value(provider, key, default, context),
      do: resolve(provider, key, default, context, &is_boolean/1)

    @impl true
    def resolve_string_value(provider, key, default, context),
      do: resolve(provider, key, default, context, &is_binary/1)

    @impl true
    def resolve_number_value(provider, key, default, context),
      do: resolve(provider, key, default, context, &is_number/1)

    @impl true
    def resolve_map_value(provider, key, default, context),
      do: resolve(provider, key, default, context, &is_map/1)

    defp resolve(%__MODULE__{instance: instance}, key, default, context, type?) do
      case Instance.evaluate(instance, key, to_context(context)) do
        %Evaluation{error: :flag_not_found} ->
          {:error, :flag_not_found}

        %Evaluation{error: nil, value: value} = evaluation ->
          if type?.(value) do
            {:ok,
             %ResolutionDetails{
               value: value,
               variant: evaluation.variant,
               reason: evaluation.reason,
               flag_metadata: flag_metadata(evaluation)
             }}
          else
            {:ok,
             %ResolutionDetails{
               value: default,
               reason: :error,
               error_code: :type_mismatch,
               error_message:
                 "flag #{key} has value #{inspect(value)}, which does not match the requested type",
               variant: evaluation.variant
             }}
          end

        %Evaluation{} = evaluation ->
          {:ok,
           %ResolutionDetails{
             value: default,
             reason: :error,
             error_code: error_code(evaluation.error),
             error_message: evaluation.error_message
           }}
      end
    rescue
      exception -> {:error, :unexpected_error, exception}
    end

    defp error_code(:type_mismatch), do: :type_mismatch
    defp error_code(_), do: :general

    defp flag_metadata(%Evaluation{} = e) do
      %{"version" => e.version, "rule_id" => e.rule_id}
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Map.new()
    end

    @doc """
    Converts an OpenFeature evaluation context into an `AshFeatureFlags.Context`.

        iex> ctx = AshFeatureFlags.OpenFeature.Provider.to_context(%{"targetingKey" => "u1", "tenant" => "acme", "plan" => "pro"})
        iex> {ctx.targeting_key, ctx.tenant, ctx.attributes}
        {"u1", "acme", %{"plan" => "pro"}}
    """
    @spec to_context(map() | nil) :: Context.t()
    def to_context(nil), do: Context.new([])

    def to_context(context) when is_map(context) do
      context = Map.new(context, fn {k, v} -> {to_string(k), v} end)
      {actor, context} = Map.pop(context, "actor")
      {tenant, context} = Map.pop(context, "tenant")
      Context.from_client(context, actor: actor, tenant: tenant)
    end

    defmodule Listener do
      @moduledoc false
      # Forwards an instance's change events to OpenFeature's event emitter.
      use GenServer

      def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

      @impl true
      def init(opts) do
        :ok = AshFeatureFlags.Subscribers.subscribe(opts.instance, :all)
        {:ok, opts}
      end

      @impl true
      def handle_info({:ash_feature_flags, _instance, %AshFeatureFlags.Event{} = event}, state) do
        details = %{
          provider: state.name,
          flags_changed: if(event.key, do: [event.key], else: []),
          message: Atom.to_string(event.type)
        }

        OpenFeature.EventEmitter.emit(state.domain, :configuration_changed, details)
        {:noreply, state}
      end

      def handle_info(_, state), do: {:noreply, state}
    end
  end
end
