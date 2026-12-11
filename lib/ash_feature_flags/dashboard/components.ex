if Code.ensure_loaded?(Phoenix.LiveView) and Code.ensure_loaded?(AshPhoenix.Form) do
  defmodule AshFeatureFlags.Dashboard.Components do
    @moduledoc """
    Function components shared by the dashboard LiveViews. Every element uses
    the `.aff-` classes of the dashboard's inline stylesheet.

        <.shell aff={@aff} flash={@flash}>
          <.enabled_switch enabled={flag.enabled} key={flag.key} disabled={@aff.read_only?} />
        </.shell>
    """

    use Phoenix.Component

    alias AshFeatureFlags.Dashboard

    @doc "Page chrome: header, read-only banner and flash messages."
    attr :aff, Dashboard, required: true
    attr :flash, :map, default: %{}
    slot :inner_block, required: true

    def shell(assigns) do
      ~H"""
      <header class="aff-header">
        <.link navigate={Dashboard.path(@aff, :index)} class="aff-brand">{@aff.title}</.link>
        <span class="aff-header-meta">
          <span class="aff-mono">{inspect(@aff.instance)}</span>
          <span :if={@aff.read_only?}> · read-only</span>
        </span>
      </header>
      <main class="aff-main">
        <div :if={@aff.read_only?} class="aff-banner" id="aff-read-only">{@aff.read_only_reason}</div>
        <div
          :for={{kind, message} <- flash_messages(@flash)}
          class={"aff-flash aff-flash-#{kind}"}
          id={"aff-flash-#{kind}"}
          role="alert"
          phx-click="lv:clear-flash"
          phx-value-key={kind}
        >
          {message}
        </div>
        {render_slot(@inner_block)}
      </main>
      """
    end

    defp flash_messages(flash) do
      for kind <- ["info", "error"], message = Phoenix.Flash.get(flash, kind), do: {kind, message}
    end

    @doc "The enable/disable switch. Sends `toggle` with `phx-value-key`."
    attr :key, :string, required: true
    attr :enabled, :boolean, required: true
    attr :disabled, :boolean, default: false
    attr :id, :string, default: nil

    def enabled_switch(assigns) do
      ~H"""
      <button
        type="button"
        id={@id}
        class={["aff-switch", @enabled && "aff-on"]}
        role="switch"
        aria-checked={to_string(@enabled)}
        aria-label={"#{if @enabled, do: "Disable", else: "Enable"} #{@key}"}
        title={if @enabled, do: "Enabled", else: "Disabled"}
        phx-click={if !@disabled, do: "toggle"}
        phx-value-key={@key}
        disabled={@disabled}
      >
      </button>
      """
    end

    @doc "A small pill."
    attr :kind, :string, default: nil
    slot :inner_block, required: true

    def badge(assigns) do
      ~H"""
      <span class={["aff-badge", @kind && "aff-badge-#{@kind}"]}>{render_slot(@inner_block)}</span>
      """
    end

    @doc "Inline errors for one field of the form."
    attr :errors, :list, required: true
    attr :field, :atom, required: true

    def field_errors(assigns) do
      assigns =
        assign(
          assigns,
          :messages,
          for({field, message} <- assigns.errors, field == assigns.field, do: message)
        )

      ~H"""
      <p :for={message <- @messages} class="aff-error">{message}</p>
      """
    end

    @doc "Renders a JSON-able value compactly."
    attr :value, :any, required: true

    def value(assigns) do
      ~H"""
      <span class="aff-mono">{format_value(@value)}</span>
      """
    end

    @doc "Formats a flag value or condition value for display."
    @spec format_value(term()) :: String.t()
    def format_value(value) when is_binary(value), do: inspect(value)
    def format_value(nil), do: "null"
    def format_value(value), do: Jason.encode!(value)

    @doc "Formats a timestamp as `YYYY-MM-DD HH:MM:SS UTC`."
    @spec format_time(DateTime.t() | NaiveDateTime.t() | nil) :: String.t()
    def format_time(nil), do: ""

    def format_time(%NaiveDateTime{} = dt),
      do: dt |> DateTime.from_naive!("Etc/UTC") |> format_time()

    def format_time(%DateTime{} = dt) do
      dt |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")
    end

    @doc "Formats rollout weights like `on 25% · off 75%`."
    @spec format_weights(map() | nil) :: String.t()
    def format_weights(nil), do: ""

    def format_weights(weights) do
      weights
      |> Enum.sort()
      |> Enum.map_join(" · ", fn {name, weight} -> "#{name} #{weight}%" end)
    end
  end
end
