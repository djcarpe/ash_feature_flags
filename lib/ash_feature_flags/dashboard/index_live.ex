if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.IndexLive do
    @moduledoc """
    The dashboard's flag list: search, tag and archived filters, enable
    toggles, version and last update. It subscribes to the instance, so the
    list follows changes made anywhere (other users, code, other nodes through
    the instance's propagation adapters).

    Mounted by `AshFeatureFlags.Dashboard.Router.feature_flags_dashboard/2`:

        feature_flags_dashboard "/flags", instance: MyApp.Flags

    Query params: `q` (search in key, description and tags), `tag`, and
    `status` (`active` (default), `archived` or `all`).
    """

    use Phoenix.LiveView

    import AshFeatureFlags.Dashboard.Components

    alias AshFeatureFlags.Dashboard
    alias AshFeatureFlags.Dashboard.Data

    @impl true
    def mount(_params, _session, socket) do
      if connected?(socket),
        do: AshFeatureFlags.Subscribers.subscribe(socket.assigns.aff.instance, :all)

      {:ok,
       assign(socket,
         flags: [],
         error: nil,
         filters: %{"q" => "", "tag" => "", "status" => "active"}
       )}
    end

    @impl true
    def handle_params(params, _uri, socket) do
      filters = %{
        "q" => params["q"] || "",
        "tag" => params["tag"] || "",
        "status" =>
          if(params["status"] in ["archived", "all"], do: params["status"], else: "active")
      }

      {:noreply,
       socket |> assign(filters: filters, page_title: socket.assigns.aff.title) |> load()}
    end

    defp load(socket) do
      case Data.list(socket.assigns.aff) do
        {:ok, flags} -> assign(socket, flags: flags, error: nil)
        {:error, message} -> assign(socket, flags: [], error: message)
      end
    end

    @impl true
    def handle_event("filter", params, socket) do
      query =
        Map.take(params, ["q", "tag", "status"])
        |> Map.reject(fn {k, v} -> k == "status" and v == "active" end)

      {:noreply, push_patch(socket, to: Dashboard.path(socket.assigns.aff, :index, query))}
    end

    def handle_event("toggle", %{"key" => key}, socket) do
      aff = socket.assigns.aff
      flag = Enum.find(socket.assigns.flags, &(&1.key == key))
      action = if flag && flag.enabled, do: :disable, else: :enable

      case Data.run(aff, key, action) do
        {:ok, flag} ->
          {:noreply,
           socket
           |> put_flash(:info, "#{flag.key} #{if flag.enabled, do: "enabled", else: "disabled"}.")
           |> load()}

        {:error, message} ->
          {:noreply, socket |> put_flash(:error, message) |> load()}
      end
    end

    @impl true
    def handle_info({:ash_feature_flags, _instance, %AshFeatureFlags.Event{}}, socket) do
      {:noreply, load(socket)}
    end

    def handle_info(_message, socket), do: {:noreply, socket}

    @impl true
    def render(assigns) do
      assigns =
        assigns
        |> assign(:visible, filter(assigns.flags, assigns.filters))
        |> assign(:tags, assigns.flags |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort())

      ~H"""
      <.shell aff={@aff} flash={@flash}>
        <form id="aff-filters" class="aff-toolbar" phx-change="filter" phx-submit="filter">
          <input
            type="search"
            name="q"
            value={@filters["q"]}
            placeholder="Search key, description or tag"
            class="aff-input"
            phx-debounce="200"
            autocomplete="off"
          />
          <select name="tag" class="aff-select">
            <option value="">All tags</option>
            <option :for={tag <- @tags} value={tag} selected={tag == @filters["tag"]}>{tag}</option>
          </select>
          <select name="status" class="aff-select">
            <option value="active" selected={@filters["status"] == "active"}>Active</option>
            <option value="archived" selected={@filters["status"] == "archived"}>Archived</option>
            <option value="all" selected={@filters["status"] == "all"}>All</option>
          </select>
          <span class="aff-spacer"></span>
          <span class="aff-muted" id="aff-count">{length(@visible)} of {length(@flags)} flags</span>
          <.link :if={!@aff.read_only?} navigate={Dashboard.path(@aff, :new)} class="aff-btn aff-btn-primary" id="aff-new">
            New flag
          </.link>
        </form>

        <div :if={@error} class="aff-errors" id="aff-list-error">{@error}</div>

        <div class="aff-card" style="padding:0">
          <table class="aff-table" id="aff-flags">
            <thead>
              <tr>
                <th>Enabled</th>
                <th>Key</th>
                <th>Kind</th>
                <th>Tags</th>
                <th>Version</th>
                <th>Updated</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={flag <- @visible}
                id={"flag-#{flag.key}"}
                class={flag.archived && "aff-archived"}
              >
                <td>
                  <.enabled_switch
                    id={"toggle-#{flag.key}"}
                    key={flag.key}
                    enabled={flag.enabled}
                    disabled={@aff.read_only? or flag.archived}
                  />
                </td>
                <td>
                  <.link navigate={Dashboard.path(@aff, {:show, flag.key})} class="aff-mono">{flag.key}</.link>
                  <.badge :if={flag.archived} kind="warn">archived</.badge>
                  <div :if={flag.description} class="aff-muted">{flag.description}</div>
                </td>
                <td>{flag.kind}</td>
                <td><.badge :for={tag <- flag.tags}>{tag}</.badge></td>
                <td class="aff-mono">v{flag.version}</td>
                <td class="aff-muted">{format_time(flag.updated_at)}</td>
              </tr>
            </tbody>
          </table>
          <div :if={@visible == []} class="aff-empty" id="aff-empty">No flags match.</div>
        </div>
      </.shell>
      """
    end

    @doc false
    def filter(flags, filters) do
      q = filters["q"] |> String.trim() |> String.downcase()
      tag = filters["tag"]

      Enum.filter(flags, fn flag ->
        status_ok =
          case filters["status"] do
            "archived" -> flag.archived
            "all" -> true
            _ -> not flag.archived
          end

        status_ok and (tag == "" or tag in flag.tags) and (q == "" or matches?(flag, q))
      end)
    end

    defp matches?(flag, q) do
      [flag.key, flag.description || "" | flag.tags]
      |> Enum.any?(&String.contains?(String.downcase(&1), q))
    end
  end
end
