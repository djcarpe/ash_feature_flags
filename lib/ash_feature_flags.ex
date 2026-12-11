defmodule AshFeatureFlags do
  @moduledoc """
  Feature flags for the Ash Framework.

  Define an instance and add it to your supervision tree:

      defmodule MyApp.Flags do
        use AshFeatureFlags, otp_app: :my_app
      end

      # config/runtime.exs
      config :my_app, MyApp.Flags,
        store: {AshFeatureFlags.Store.Ash, resource: MyApp.FeatureFlags.Flag},
        cache: {AshFeatureFlags.Cache.ETS, []},
        propagation: [AshFeatureFlags.Propagation.PG]

      # application.ex
      children = [MyApp.Repo, MyApp.Flags, MyAppWeb.Endpoint]

  Then evaluate anywhere:

      MyApp.Flags.enabled?(:new_checkout, actor: current_user)
      MyApp.Flags.value(:checkout_theme, "classic", actor: current_user, attributes: %{"country" => "NL"})
      MyApp.Flags.evaluate(:checkout_theme, actor: current_user)
      MyApp.Flags.evaluate_all(actor: current_user)

  And react to changes:

      MyApp.Flags.subscribe()
      receive do
        {:ash_feature_flags, MyApp.Flags, %AshFeatureFlags.Event{key: key}} -> ...
      end

  Options (given to `use`, in app config under the instance module, or to the
  child spec; later sources win):

  #{Spark.Options.docs(AshFeatureFlags.Instance.schema())}
  """

  alias AshFeatureFlags.{Evaluation, Instance, Subscribers}

  defmacro __using__(opts) do
    quote location: :keep, bind_quoted: [opts: opts] do
      @ash_feature_flags_opts opts

      @doc "Child spec for the supervision tree. Options override `use` and app config."
      def child_spec(runtime_opts \\ []) do
        %{
          id: __MODULE__,
          start: {__MODULE__, :start_link, [runtime_opts]},
          type: :supervisor
        }
      end

      @doc false
      def start_link(runtime_opts \\ []) do
        case Instance.config(__MODULE__, @ash_feature_flags_opts, runtime_opts) do
          {:ok, config} -> Instance.start_link(__MODULE__, config)
          {:error, error} -> {:error, error}
        end
      end

      @doc "Returns true when the flag evaluates to `true` (boolean flags) for the context."
      def enabled?(key, ctx \\ []), do: AshFeatureFlags.enabled?(__MODULE__, key, ctx)

      @doc "Returns the flag's value for the context, or `default` when it cannot be evaluated."
      def value(key, default, ctx \\ []), do: AshFeatureFlags.value(__MODULE__, key, default, ctx)

      @doc "Returns the served variant name, or nil."
      def variant(key, ctx \\ []), do: Instance.evaluate(__MODULE__, key, ctx).variant

      @doc "Evaluates one flag and returns the full `%AshFeatureFlags.Evaluation{}`."
      def evaluate(key, ctx \\ []), do: Instance.evaluate(__MODULE__, key, ctx)

      @doc "Evaluates every (non-archived) flag. Returns `%{key => %AshFeatureFlags.Evaluation{}}`."
      def evaluate_all(ctx \\ []), do: Instance.evaluate_all(__MODULE__, ctx)

      @doc "Fetches one flag definition (stores that provide definitions)."
      def get_flag(key, ctx \\ []), do: Instance.fetch_flag(__MODULE__, key, ctx)

      @doc "Lists flag definitions."
      def list_flags(ctx \\ []), do: Instance.list_flags(__MODULE__, ctx)

      @doc "Creates or updates a flag (writable stores only)."
      def put_flag(attrs, opts \\ []), do: Instance.put_flag(__MODULE__, attrs, opts)

      @doc "Deletes a flag (writable stores only)."
      def delete_flag(key, opts \\ []), do: Instance.delete_flag(__MODULE__, key, opts)

      @doc "Subscribes the caller to change events (`:all` or a list of keys)."
      def subscribe(keys \\ :all), do: Subscribers.subscribe(__MODULE__, keys)

      @doc "Removes the caller's subscriptions."
      def unsubscribe, do: Subscribers.unsubscribe(__MODULE__)

      @doc "Clears every cache layer and tells subscribers that anything may have changed."
      def refresh, do: Instance.refresh(__MODULE__)

      @doc "Publishes a change event from this node."
      def publish(event), do: Instance.publish(__MODULE__, event)
    end
  end

  @doc "See the generated `enabled?/2`."
  def enabled?(instance, key, ctx \\ []) do
    case Instance.evaluate(instance, key, ctx) do
      %Evaluation{error: nil, value: true} -> true
      _ -> false
    end
  end

  @doc "See the generated `value/3`."
  def value(instance, key, default, ctx \\ []) do
    case Instance.evaluate(instance, key, ctx) do
      %Evaluation{error: nil, value: value} -> value
      _ -> default
    end
  end
end
