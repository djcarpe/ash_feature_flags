if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.Hooks do
    @moduledoc """
    The dashboard's own `on_mount` hook. The router macro appends it after the
    host's hooks, so the actor and tenant can be read from assigns those hooks
    set (for example `:current_user`):

        feature_flags_dashboard "/flags",
          instance: MyApp.Flags,
          on_mount: [{MyAppWeb.UserAuth, :ensure_admin}],
          actor: :current_user

    It assigns `@aff`, an `%AshFeatureFlags.Dashboard{}`.
    """

    @doc "Builds `%AshFeatureFlags.Dashboard{}` from the router config and assigns it as `@aff`."
    @spec on_mount(map(), map() | :not_mounted_at_router, map(), Phoenix.LiveView.Socket.t()) ::
            {:cont, Phoenix.LiveView.Socket.t()}
    def on_mount(config, _params, _session, socket) do
      # Honour an endpoint mounted under a path (`url: [path: "/app"]`).
      base = socket.endpoint.path("/") |> String.trim_trailing("/")

      aff =
        AshFeatureFlags.Dashboard.build(%{config | prefix: base <> config.prefix}, socket.assigns)

      {:cont, Phoenix.Component.assign(socket, :aff, aff)}
    end
  end
end
